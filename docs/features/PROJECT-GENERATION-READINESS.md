# 项目生成 Agent 成熟度现状

> 核对日期：2026-12-07 | 基线：`master@fc88efb2` | 范围：`app/agent`、`app/api/v1/ai_agent`

## 结论

单机、单 worker、legacy 引擎下，项目生成 Agent 已能完成「需求 → 架构 → 多文件生成 → 校验与审查 → 落盘 → 下载」的闭环，功能层面可用。

生产级完善度仍差三块：多 worker 续跑与恢复缺独立验收、双引擎与双调度器尚未收敛、18 项已声明能力仍是零生产消费的实验状态。下文按「已具备 / 未完善」给出可核对的依据。

## 规模与入口

- `app/agent` 下 194 个 Python 文件、约 67.8k 行；仓库内引用 `app.agent` 的测试文件 679 个（静态 grep 口径）。
- 生成入口：`/api/v1/agent/orchestrate/stream`（主流式）、`/api/v1/agent/orchestrate`（同步）、`/api/v1/agent/modify`（增量）、`/api/v1/agent/generate`。
- 编排主体：`app/agent/orchestrator.py` 的 `OrchestratorAgent`，组合 `GenerationMixin`、`FilesMixin`、`TestingMixin`、`ProgressMixin`、`RequirementAssociationMixin`、`UtilsMixin`。
- 生成分派：`GenerationMixin.generate` 按 `incremental` 与 `spec_first` 选择增量、Spec-first 或传统路径。

## 已具备的能力

| 能力 | 实现位置 | 状态 |
| --- | --- | --- |
| 传统多文件生成 | `orchestrator_generation/traditional_generate.py` | 可用 |
| Spec-first 生成 | `orchestrator_generation/spec_first_generate.py` | 可用 |
| 增量修改 | `orchestrator_generation/incremental_modify.py` | 可用 |
| 复杂度分析与模型分档 | `complexity.py`、`dynamic_model_router.py` | 可用 |
| 需求关联与需求增强 | `orchestrator_requirements/` | 可用 |
| 依赖图与拓扑分层生成 | `dependency_graph.py`、`orchestrator_files.py` | 可用 |
| 规格缓存与成本预估 | `spec_cache.py`、`orchestrator_progress.py` | 可用 |
| 代码审查与语法校验 | `code_reviewer.py`、`code_validator.py` | 可用 |
| 错误恢复循环 | `error_recovery.py`、`orchestrator_generation/error_recovery.py` | 可用 |
| 完整性校验与缺失文件补齐 | `integrity_validator.py`、`orchestrator_generation/coverage_checker.py` | 可用 |
| 架构师默认架构回退 | `architect.py` | 可用，标记 `used_default_architecture` |
| 语言骨架生成 | `adapters/boilerplate.py` | 可用 |
| Spec-first 符号表 | `symbol_table.py` | 可用 |
| 本地检索注入上下文 | `retrieval/`、`compact_project_context_for_file` | 可用 |
| 上下文装配与四级预算 | `context_assembler.py`、`orchestration/budget.py` | 已接线（`wired`） |

真实链路证据见 `.monkeycode/docs/PENDING-VERIFICATION.md`：真实 SiliconFlow 凭据下 `POST /api/v1/agent/orchestrate/stream` 跑到 `done`，`success=true`、`total_files_created=5`、`total_files_failed=0`，架构检查「通过=True、违规=0、一致性得分=1.00」，产物落盘 `projects/1/llm-static-1790424943/`。

## 未完善项

### 1. 默认引擎仍是 legacy，core 未通过评估

`app/agent/orchestration/routing.py` 中 `DEFAULT_ENGINE = LEGACY_ENGINE`。core 引擎在固定 24 例评估矩阵上的 engineering/quality 通过率为 0/24、`target_met=false`，因此只能显式 opt-in（`engine="core"` 或 `AGENT_ORCHESTRATION_ENGINE=core`）。门禁见 `tests/unit/test_orchestration_default_engine.py`，矩阵入口为 `tests/manual/run_core_evaluation_matrix.py`。

影响：`OrchestratorCore` 是控制面包装层，核心生成职责仍由旧引擎承担；新架构没有替代旧实现。

### 2. 18 项能力零生产消费

`app/agent/capability_registry.py` 共登记 20 项能力，仅 `ContextAssembler`、`ExecutionBudget` 标为 `wired`，其余 18 项标为 `experimental`，仅由单测维持。清单如下：

| 能力 | 模块 |
| --- | --- |
| MultiModelAgent | `app/agent/multi_model_agent.py` |
| ModelGateway | `app/agent/orchestration/model_gateway.py` |
| register_recoverable_workflow_factory | `app/agent/workflow_registry.py` |
| CandidateValidationRouter | `app/agent/synthesis_validation.py` |
| validate_model_operation_v0 | `app/agent/synthesis_validation.py` |
| route_generation | `app/agent/orchestration/engine_router.py` |
| compare_shadow_results | `app/agent/orchestration/engine_router.py` |
| CloudLearningHub | `app/agent/cloud_learning_hub.py` |
| ConsistencyChecker | `app/agent/consistency_checker.py` |
| FastApiCrudRenderer | `app/agent/constrained_generation.py` |
| build_report_from_file | `app/agent/evaluation_runner.py` |
| FixPatternCache | `app/agent/fix_pattern_cache.py` |
| validation_targets_for_workflow | `app/agent/framework_profiles/validation.py` |
| parse_multi_review_response | `app/agent/multi_angle_review.py` |
| project_change_plan | `app/agent/orchestration/ir_projection.py` |
| StrategyLearner | `app/agent/strategy_learner.py` |
| UserPreferenceLearner | `app/agent/user_preference_learner.py` |
| CodeReviewAgent | `app/utils/review/code_review_agent.py` |

影响：这些模块容易被读成「已完成能力」。`tests/unit/test_capability_registry.py` 会校验它们确实零生产消费，接线后必须同步更新登记表。

### 3. 架构级技术债显式延期

`docs/TECH-DEBT.md` 中仍在的 Agent 项：

- `topology_scheduler.py` 与 `orchestration/generation_scheduler.py` 双调度器并存，`/generate` 与 `/orchestrate` 双 agent 路径并存；主路径确定前无可合并目标。
- StateGraph 生产入口仍以单节点 legacy wrapper 为主。
- 跨工作台续跑与多 worker 恢复缺独立验收。

### 4. 多 worker 正确性依赖部署约束

进程内 scheduler 在多 API worker 下可能重复执行。生产 API 服务设 `ENABLE_SCHEDULER=false`，调度改由独立服务 `python -m app.db.scheduler_runner` 承担；单机单 worker 才稳。该约束属设计取舍，排障时需先确认部署形态。

## 优先级建议

1. 补多 worker 续跑与恢复的独立验收，覆盖 `agent_host.py` 与 `state/` 的恢复路径。
2. 明确 legacy 为唯一生产路径，归档或隔离 core 实验分支；若继续推进 core，先补一份通过的评估矩阵证据。
3. 逐项处理 18 个 `experimental` 能力：接入主链路的改为 `wired` 并补验收，不计划的标记下线理由，避免登记表持续膨胀。
4. 视产品需要再收敛双调度器与双 agent 基类，属架构级改动，风险高于收益。

## 复现与核对

```bash
# 引擎默认值与门禁
python3 -m pytest tests/unit/test_orchestration_default_engine.py -q

# 能力登记表与实际消费一致性
python3 -m pytest tests/unit/test_capability_registry.py -q

# 传统与严格 CLI 生成验收
python3 -m pytest tests/manual/test_traditional_generation_acceptance.py tests/manual/test_strict_cli_generation_acceptance.py -q
```

## 代码索引

- `app/agent/orchestrator.py`
- `app/agent/orchestrator_generation/`
- `app/agent/orchestration/`
- `app/agent/capability_registry.py`
- `app/agent/dependency_graph.py`
- `app/agent/spec_cache.py`
- `app/agent/state/`
- `app/api/v1/ai_agent/`
- `tests/unit/test_orchestration_default_engine.py`
- `tests/unit/test_capability_registry.py`
- `docs/TECH-DEBT.md`
- `docs/architecture/AGENT-ARCHITECTURE-REVIEW.md`
