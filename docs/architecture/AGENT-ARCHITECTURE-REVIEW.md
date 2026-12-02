# Agent 子系统架构复核

复核分支：`260919-review-agent-quality`（基线 `master@7790338`）
范围：`app/agent`、`app/agent/orchestration`、生成入口分层与状态归属。

> 复核更新（`master@4b863066`，2026-12-01）：下列原文保留为 9 月基线叙述，
> 部分结论已被后续重构改变，以本节为准。
>
> - 第一节「12 处私有成员访问」已消除：`adapters.py` 现经 `GenerationAgentPort` 调用，
>   `grep -c 'self\\.agent\\._' app/agent/orchestration/adapters.py` 结果为 0；
>   `runtime.py` 改为 `adapter.bind_shared_context(context)`，不再写私有字段。
> - `agent -> api` 反向依赖清零：`grep -rn 'from app\\.api' app/agent` 无结果
>   （PR #55 下沉 `PROJECTS_BASE_DIR`、Host 动作改注册式）。
> - 第二节 `/generate` 的 core 直通已移除：该端点无 engine 选择器，不再注册 `core_handler`，
>   core 生成统一经 `/orchestrate`；`route_generation`/`compare_shadow_results` 无生产消费方，
>   已登记为 `experimental`。
> - 双向依赖 5 组现仅剩 3 组：`workflow_registry -> agent_host` 反向边已消除，
>   余下 `models <-> dynamic_model_router` 与两组 ppt 仍为函数内延迟导入的分层倒置。
> - 仍未收敛且本轮不动的项：双调度器、多状态载体、StateGraph 单节点入口、双 agent 基类，
>   原因见第六节第 3、4 条与 `docs/TECH-DEBT.md`。

## 核心判断

新的 `orchestration` 层在结构上是旧引擎之上的一层控制面，依赖方向朝内指向旧实现。
它被当作「新架构」，但它没有承担生成职责，也没有替代旧引擎。
由此派生出本仓库最主要的架构风险：同一职责存在两套并行实现，且新实现依赖旧实现。

## 一、依赖方向是反的

`orchestration/adapters.py` 是 core 的适配层，却直接读写被包装 agent 的私有成员，
共 12 处：

```
adapters.py:214   self.agent._initialize_components(...)
adapters.py:330   self.agent._generate_single_file(...)
adapters.py:349   self.agent._select_model_for_file(...)
adapters.py:672   self.agent._select_model_for_file(...)
adapters.py:770   self.agent._select_engineer(...)
adapters.py:771   self.agent._generate_file_with_model(...)
adapters.py:785   self.agent._generate_single_file(...)
adapters.py:848   self.agent._validate_content_syntax(...)
adapters.py:917   self.agent._initialize_components(...)
adapters.py:1099  self.agent._initialize_components_fast(...)
adapters.py:1131  self.agent._build_project_summary_from_graph(...)
adapters.py:1132  self.agent._analyze_changes_with_architect(...)
```

反向依赖（`runtime.py:87-88` 从外部写入适配器私有字段）同样存在：

```python
if hasattr(adapter, "_shared_context"):
    adapter._shared_context = context
```

这构成一个倒置的迁移边界：新层通过私有接口调用旧层。
旧层的内部重构会直接击穿新层，而新层的存在并不能降低旧层的复杂度。

另外 `agent` 反向依赖上层 Web 层，破坏了分层方向（4 处）：

```
app.agent.orchestrator      -> app.api.v1.ai_agent.project_config
app.agent.workflow_registry -> app.api.v1.agent_host
```

## 二、同一职责两套并行实现

| 职责 | 实现 A | 实现 B | 现状 |
| --- | --- | --- | --- |
| 生成 agent 基类 | `app/utils/agent_core.py`（2628 行） | `app/agent/orchestrator.py` + 6 mixin（约 10k 行，210 方法） | `/generate` 用 A，`/orchestrate` 与 `/modify` 用 B |
| 文件调度 | `app/agent/topology_scheduler.py`（`max_retries=2`） | `app/agent/orchestration/generation_scheduler.py`（`max_retries=2`） | 两者都做依赖序生成与重试；core 调度器再逐文件调回旧 agent |
| 任务状态 | `SharedContext`（`files` / `dependencies` / `phases`） | `OrchestrationState`（`metadata` / `diagnostics`） | 同一次运行同时存在 |
| 代码校验 | `app/agent/code_validator.py` | `app/utils/agent_core.py` 内另一份 | 两份并存 |
| 多角度审查 | `app/agent/multi_angle_review.py` | `app/utils/agent_skills.py` 内同步版 | 前者生产零引用 |

引擎分流由 `orchestration/routing.py` 决定，默认值是 legacy：

```python
value = (requested or os.getenv("AGENT_ORCHESTRATION_ENGINE", LEGACY_ENGINE)).strip().lower()
```

`/generate` 上的 `core_handler` 是直通实现，不经过 `OrchestratorCore`
（`generate_endpoints.py:91-93`）：

```python
async def run_core(_state):
    # The core route keeps the established generator behind the new boundary
    return await run_generate(_state)
```

于是 `engine_router.route_generation` 与 `compare_shadow_results` 这套影子对比能力，
在最大的一条生成入口上比较的是同一段逻辑。

该直通已在 `260919-refactor-agent-engine-routing`（PR #56）移除：`/generate` 没有
engine 选择字段，不再注册 `core_handler`，core 生成统一经 `/orchestrate` 进入；
`route_generation` 与 `compare_shadow_results` 无生产消费方，已在
`capability_registry` 登记为 `experimental`。

## 三、状态权威缺失

同一次生成任务的状态分散在至少五处，且各自持久化：

| 载体 | 位置 | 现有文件量 |
| --- | --- | --- |
| 旧 agent 内存态 | `OrchestratorAgent._generated_contents` / `generated_files` | 进程内 |
| `SharedContext` | 内存对象，core 与适配器共享同一实例 | 进程内 |
| `OrchestrationState` | `data/orchestration_core_checkpoints/` | 430 |
| 旧检查点 | `data/agent_state_checkpoints/` | 1325 |
| Agent Host 会话 | `data/agent_host_sessions/` | 2063 |

`OrchestrationCheckpointStore` 每次只保留一份快照，且 schema 版本不匹配直接抛错，
没有迁移路径。核心问题是：没有单一权威状态，任何恢复、审计、并发控制
都需要同时对齐多个载体，这是竞态修复反复出现的结构性原因。

## 四、抽象没有闭环

`WorkflowIR` 被写入 `state.metadata`，下游只有 `runtime.py:_workflow_projection`
把它投影给 API。系统内部没有读取方，因此 IR 是「写出来给人看的」，
没有参与调度决策或恢复，不构成约束。

`capability_registry.py` 自身生产零引用，靠测试维持。它记录「哪些能力没接线」。
原先只有单符号消费门禁，整模块零引用的能力可以绕过登记继续累积，因此
`260919-chore-capability-inventory-gate` 补上整模块清单校验：扫描 `app/` 的
导入与属性引用，任何零引用的 `app/agent` 模块都必须登记，否则测试失败。
登记表由此从「清单」变成「约束」。

`app/agent` 180 个模块（不含 `__init__`）中，12 个生产零引用（以门禁
`test_zero_reference_modules_are_declared` 的实时计算为准）：

```
app.agent.synthesis_validation        app.agent.consistency_checker
app.agent.constrained_generation      app.agent.multi_angle_review
app.agent.strategy_learner            app.agent.cloud_learning_hub
app.agent.user_preference_learner
app.agent.fix_pattern_cache           app.agent.evaluation_runner
app.agent.capability_registry         app.agent.orchestration.ir_projection
app.agent.framework_profiles.validation
```

这 12 个模块逐个核对后确认均为刻意保留的实验性能力（多数来自 2026-09-05 /
09-09 的特征提交），本轮不删除，已全部登记到 `capability_registry` 并纳入上述
整模块清单门禁。

`OrchestratorAgent` 用 6 个 mixin 拆成多文件，但拆的是文件而非职责：
类仍是 210 个方法、约 10k 行的单一实体，`_PlannedAgentAdapter` 又把它 20 多个方法
重新暴露一遍。继承被用来规避单文件长度，而不是建立稳定接口。

双向依赖 5 组（已用 `tests/unit/test_module_import_cycles.py` 静态核对导入期循环）：

```
app.agent.dynamic_model_router <-> app.agent.models
app.agent.framework_profiles  <-> app.agent.framework_profiles.workspace
app.agent.workflow_registry   <-> app.api.v1.agent_host
app.api.v1.aiGeneratorPptx    <-> app.services.ppt_quality_orchestrator
app.api.v1.aiGeneratorPptx    <-> app.services.ppt_template_samples
```

其中只有 `framework_profiles <-> framework_profiles.workspace` 是导入期循环，
靠 `__init__.py` 末尾 `# noqa: E402` 的延迟导入掩盖，已由
`260919-refactor-drop-framework-profile-cycle` 修复（类型下沉到 `types.py`）。
其余四组的反向边都在函数体内延迟导入，因此是分层倒置而非导入期循环：
`models -> dynamic_model_router`、`workflow_registry -> agent_host`、
`ppt_* -> aiGeneratorPptx` 都在函数内部导入。

## 五、这些结构造成的可观测后果

1. 修复无法在一个地方完成。同一个语义缺陷需要在 legacy agent、core 适配器、
   两套调度器之间同步，这正是近期 fix 提交密集且无收敛的机制来源
   （近 60 天 fix 186 / feat 85，90 天内无 revert）。
2. 新架构不承担主路径风险。默认引擎是 legacy，`/generate` 的 core 是直通，
   因此新层的正确性从未在真实流量下被验证，测试也只覆盖接线。
3. 并发与恢复问题的修复只能逐点加固。多份状态载体没有权威，
   `orchestration` 的检查点、旧检查点与 Host 会话各写一份，难以一次性收敛。

## 六、优先级建议

1. 反转依赖方向。为 core 定义生成端口接口，让适配器依赖端口，
   由旧 agent 去实现端口，消除 `adapters.py` 的 12 处私有调用与
   `runtime.py` 的私有字段写入。这是让新层真正成为架构边界的前提。
   **已完成**：`260919-refactor-agent-orchestration-ports`（PR #55）引入
   `GenerationAgentPort`，适配器改走端口，`agent -> api` 反向依赖清零。
2. 选定单一默认引擎。**已决策**：legacy 为唯一受支持默认，core 保持
   实验性 opt-in，并加门禁禁止 core 在通过评估矩阵前成为默认。
   依据是固定 24 例矩阵的 `engineering/quality` 通过率为 0/24、
   `target_met=false`；把默认改为 core 会让默认路径端到端通过率退化到 0。
   门禁见 `tests/unit/test_orchestration_default_engine.py`，
   默认值来源为 `routing.DEFAULT_ENGINE`。
   因此本轮不把 core 抬为主路径：影子对比与引擎分流保留，但不再有
   「默认随时可能切换」的隐含不确定性。
3. 合并调度与状态。一个调度器、一份权威任务状态，
   其余载体退化为投影或缓存。
   该目标依赖第 2 项的引擎收敛：两套调度器分别服务 legacy 与 core，
   在默认引擎与主路径确定前没有可合并的目标，因此本轮未做。
4. 收敛 agent 基类。`/generate` 与 `/orchestrate` 应共用同一 agent 抽象，
   消除「两个类都叫 agent」的分裂。
   同上，依赖第 2 项的主路径决策。
5. 消解 `agent -> api` 反向依赖。把 `PROJECTS_BASE_DIR`、
   `agent_host` 这类上层产物下沉到领域层，或在装配点注入。
   **已完成**：`PROJECTS_BASE_DIR` 下沉到 `app/core/paths.py`，
   Host 动作派发改为注册式，见 PR #55。

## 附录：复核命令

```bash
# 适配器跨越边界访问私有成员
grep -n 'self\.agent\._' app/agent/orchestration/adapters.py

# 默认引擎
grep -n 'LEGACY_ENGINE\|CORE_ENGINE' app/agent/orchestration/routing.py

# /generate 的 core 直通
sed -n '85,95p' app/api/v1/ai_agent/generate_endpoints.py

# 两套调度器
grep -n 'max_retries' app/agent/topology_scheduler.py app/agent/orchestration/generation_scheduler.py

# 状态载体文件量
for d in data/orchestration_core_checkpoints data/agent_state_checkpoints data/agent_host_sessions; do
  echo "$d: $(ls "$d" | wc -l)"
done

# agent 反向依赖上层
grep -rn 'from app.api' app/agent --include='*.py' | grep -v __pycache__
```
