import asyncio
import difflib
import json
import logging
import os
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Any

# P2 清理：删除死常量 MAX_CONCURRENT_LLM_CALLS
# 之前这里有一行：MAX_CONCURRENT_LLM_CALLS = int(os.environ.get("CM_MAX_CONCURRENT_LLM_CALLS", "4"))
# 但全 app/ 没人 import 它。真正的信号量用的是 specialist_base.py:17 的硬编码 6。
# （specialists.py:1 也从 specialist_base 导入同名常量，不是这里）

MAX_CONTENT_FOR_CONTEXT = int(os.environ.get("CM_MAX_CONTENT_FOR_CONTEXT", "3000"))

logger = logging.getLogger(__name__)

PROGRESS_LABELS = {
    # 粗粒度阶段（_update_phase 设定，经 _current_phase 输出）
    "initializing": "初始化",
    "analyzing": "分析需求",
    "generating": "正在生成代码",
    "validating": "项目验证",
    "evaluation": "评估项目",
    "running_tests": "运行测试",

    # 细粒度阶段（_report_progress(phase=...) 直接输出）
    "analyzing_complexity": "分析项目复杂度",
    "assigning_models": "分配 AI 模型",
    "initializing_roles": "初始化专家角色",
    "cost_estimation": "预估生成成本",
    "dependency_graph": "构建文件依赖关系",
    "generating_file": "正在生成文件",
    "file_generated": "文件生成完成",
    "react_fallback": "启用增强生成模式",
    "pause_for_approval": "等待人工确认",
    "file_rejected": "文件已被拒绝",
    "validating_file": "验证文件内容",
    "reviewing_file": "审查代码质量",
    "api_contract_check": "检查 API 一致性",
    "final_validation": "最终项目验证",
    "dependency_graph_built": "依赖关系构建完成",
    "generating_layer": "正在生成分层文件",
    "layer_completed": "分层生成完成",
    "test_execution": "运行自动化测试",
    "test_passed": "测试全部通过",
    "test_failed": "测试存在失败",
    "auto_repair": "自动修复测试问题",
    "repair_completed": "修复完成",
    "saving_memory": "保存项目经验",
    "generation_complete": "项目生成完成",
    "incremental_analysis": "分析变更内容",
    "incremental_no_changes": "无变更，跳过生成",
    "tests_passed": "测试全部通过",
    "tests_failed_recovering": "测试失败，正在自动修复",
    "recovery_success": "自动修复成功",
    "recovery_failed": "自动修复失败",
    "requirement_association": "需求联想增强",
    "cross_file_validation": "跨文件一致性检查",
    "cross_file_fix": "自动修复一致性问题",
    "architecture_review": "架构设计审查",
    "cost_tracking": "成本追踪",
    "token_usage": "Token 用量统计",
    "react_tool_call": "搜索项目文件",
    "react_tool_result": "获取搜索结果",
    "react_generating": "基于上下文生成代码",

    # 评估阶段子步骤（evaluate_mixin.py）
    "designing_analysis": "设计评估维度",
    "requirement_analysis": "需求深度分析",
    "deep_evaluation": "深度评估中",

    # 需求联想阶段子步骤（orchestrator_requirements/mixin.py）
    "detecting_domain": "识别需求领域",
    "searching_history": "搜索历史项目",
    "deep_association": "深度关联分析",
    "devil_review": "对立面审查",
    "building_result": "构建联想结果",

    # 终态
    "complete": "完成",
}

@dataclass
class CostTracker:
    """成本追踪器"""
    total_tokens: int = 0
    prompt_tokens: int = 0
    completion_tokens: int = 0
    total_cost_usd: float = 0.0
    llm_calls: int = 0
    model_costs: dict[str, float] = field(default_factory=dict)
    model_tokens: dict[str, dict[str, int]] = field(default_factory=dict)
    start_time: float = 0.0

    def add_usage(self, model: str, prompt_tokens: int, completion_tokens: int, cost_usd: float = 0.0):
        """添加 token 用量"""
        self.llm_calls += 1
        self.prompt_tokens += prompt_tokens
        self.completion_tokens += completion_tokens
        self.total_tokens = self.prompt_tokens + self.completion_tokens
        self.total_cost_usd += cost_usd

        if model not in self.model_tokens:
            self.model_tokens[model] = {"prompt": 0, "completion": 0}
        self.model_tokens[model]["prompt"] += prompt_tokens
        self.model_tokens[model]["completion"] += completion_tokens

        if model not in self.model_costs:
            self.model_costs[model] = 0.0
        self.model_costs[model] += cost_usd

    def get_summary(self) -> dict[str, Any]:
        """获取成本摘要"""
        elapsed = time.time() - self.start_time if self.start_time else 0
        return {
            "total_tokens": self.total_tokens,
            "prompt_tokens": self.prompt_tokens,
            "completion_tokens": self.completion_tokens,
            "total_cost_usd": round(self.total_cost_usd, 4),
            "llm_calls": self.llm_calls,
            "elapsed_seconds": round(elapsed, 1),
            "tokens_per_second": round(self.total_tokens / elapsed, 1) if elapsed > 0 else 0,
            "model_costs": self.model_costs,
            "model_tokens": self.model_tokens
        }


class ProgressMixin:
    """进度/事件推送 Mixin。

    不定义 `_pending_tasks` 类属性：那会让所有实例共享同一 set（多
    orchestrator 并发时不同事件循环的 task 混在一起）。`_track_task` 在
    实例上惰性创建。
    """

    # 阶段 -> (起止百分比, 参与内部进度的步骤)。步骤名同时接受
    # PROGRESS_LABELS 的中文标签和 spec-first 使用的英文 step id。
    _OVERALL_BUCKETS = (
        (0.0, 18.0, {
            "analyzing_complexity", "assigning_models", "initializing_roles",
            "mcp_tools_loaded", "context_initialized", "分析项目复杂度",
            "分配 AI 模型", "初始化专家角色",
        }),
        (18.0, 30.0, {
            "cache_hit", "cache_loaded", "requirement_association",
            "specs_completed", "specs_failed", "需求联想增强",
        }),
        (30.0, 40.0, {
            "architecture_design", "awaiting_user_decision",
            "user_decision_timeout", "cost_estimation", "pause_for_cost_approval",
            "预估生成成本",
        }),
        (40.0, 46.0, {
            "dependency_graph_built", "dependency_graph", "dynamic_topology_start",
            "构建文件依赖关系",
        }),
        (46.0, 86.0, {
            "generating_file", "starting_layer", "skipping_existing_file",
            "generating_layer", "cross_validation", "cross_validation_skipped",
            "dynamic_topology_complete", "files_generated", "file_generated",
            "正在生成文件", "正在生成分层文件",
        }),
        (86.0, 100.0, {
            "integrity_validated", "final_validation", "validation_cache_hit",
            "tests_passed", "tests_failed_recovering", "recovery_success",
            "recovery_failed", "complete",
        }),
    )

    # 细粒度步骤可能跨阶段，事件里的 phase 必须跟着步骤走，
    # 否则整个文件生成过程都会显示成「分析需求」。
    _PHASE_FOR_STEP = {
        "dependency_graph_built": "generating",
        "dynamic_topology_start": "generating",
        "starting_layer": "generating",
        "generating_layer": "generating",
        "generating_file": "generating",
        "file_generated": "generating",
        "skipping_existing_file": "generating",
        "cross_validation": "generating",
        "cross_validation_skipped": "generating",
        "dynamic_topology_complete": "generating",
        "files_generated": "generating",
        "integrity_validated": "validating",
        "final_validation": "validating",
        "validation_cache_hit": "validating",
    }

    def _overall_progress_for(self, step: str, current: int, total: int) -> float:
        """把细粒度步骤折算成 0-100 的整体进度，文件生成阶段占最大权重。"""
        step = str(step or "")
        for start, end, steps in self._OVERALL_BUCKETS:
            if step not in steps:
                continue
            fraction = (current / total) if total and total > 0 else 0.0
            fraction = min(max(fraction, 0.0), 1.0)
            return start + (end - start) * fraction
        return getattr(self, "_overall_high_water", 0.0)

    def _track_task(self, task: "asyncio.Task") -> None:
        """登记后台推送 task，并按实例隔离。"""
        tasks = getattr(self, "_pending_tasks", None)
        if tasks is None:
            tasks = set()
            self._pending_tasks = tasks
        tasks.add(task)
        task.add_done_callback(self._on_task_done)

    def _on_task_done(self, task: "asyncio.Task") -> None:
        """task 完成回调：移除引用并消费异常。

        只 discard 不取异常会让 asyncio 打出「Task exception was never
        retrieved」告警且异常信息丢失。
        """
        tasks = getattr(self, "_pending_tasks", None)
        if tasks is not None:
            tasks.discard(task)
        if task.cancelled():
            return
        exc = task.exception()
        if exc is not None:
            logger.error(f"异步事件推送失败: {exc}")

    def _report_progress(self, step: str, current: int, total: int, callback: Callable | None = None, **kwargs):
        percentage = round((current / total * 100) if total > 0 else 0, 1)

        elapsed = 0
        eta_seconds = 0
        if self._start_time:
            elapsed = time.time() - self._start_time
        # 用本步骤自身的完成速率估算剩余时间。此前用全局耗时除以单阶段的
        # current/total，阶段一换分母就会把 ETA 放大数倍。
        now = time.time()
        tracks = getattr(self, "_progress_tracks", None)
        if tracks is None:
            tracks = {}
            self._progress_tracks = tracks
        track = tracks.get(step)
        if (
            track is None
            or current < track["last_current"]
            or now - track["last_time"] > 300
        ):
            track = {"start_time": now, "start_current": current,
                     "last_time": now, "last_current": current}
            tracks[step] = track
        else:
            track["last_time"] = now
            track["last_current"] = current
        if 0 < current < total:
            span = now - track["start_time"]
            done = current - track["start_current"]
            if span > 0.5 and done > 0:
                eta_seconds = (total - current) / (done / span)

        overall = self._overall_progress_for(step, current, total)
        high_water = max(getattr(self, "_overall_high_water", 0.0), overall)
        if step in ("complete", "generation_complete"):
            high_water = 100.0
        self._overall_high_water = high_water

        step_phase = self._PHASE_FOR_STEP.get(
            str(step or ""), getattr(self, "_current_phase", None)
        )
        progress = {
            "type": "progress",
            "step": step,
            "phase": step_phase,
            "current": current,
            "total": total,
            "percentage": percentage,
            "overall_percentage": round(high_water, 1),
            "elapsed_seconds": round(elapsed, 1),
            "eta_seconds": round(eta_seconds, 1),
            **kwargs
        }
        self._emit_event(progress, label="进度回调", callback=callback)

    def _report_file_event(self, file_path: str, content: str, description: str = "", file_type: str = "", operation: str = "create", **kwargs):
        """增强的文件事件，包含文件大小和复杂度"""
        file_size = len(content.encode('utf-8'))
        complexity = self._estimate_complexity(content, file_type)

        event = {
            "type": "file",
            "path": file_path,
            "content": content,
            "description": description,
            "file_type": file_type,
            "operation": operation,
            "file_size": file_size,
            "file_size_human": self._humanize_size(file_size),
            "complexity": complexity,
            "line_count": content.count('\n') + 1,
            **kwargs
        }
        self._emit_event(event, label="文件事件")

    def _report_file_diff_event(self, file_path: str, old_content: str, new_content: str, operation: str = "create"):
        """增强的文件差异事件"""
        changes = self._calculate_changes(old_content, new_content)
        event = {
            "type": "file_diff",
            "path": file_path,
            "old_content": old_content,
            "new_content": new_content,
            "operation": operation,
            "changes": changes,
            "old_line_count": old_content.count('\n') + 1 if old_content else 0,
            "new_line_count": new_content.count('\n') + 1 if new_content else 0,
            "size_delta": len(new_content.encode('utf-8')) - len(old_content.encode('utf-8')) if old_content else len(new_content.encode('utf-8'))
        }
        self._emit_event(event, label="文件差异事件")

    def _report_model_info(self, agent: str, model: str, **kwargs):
        """增强的模型信息事件"""
        event = {
            "type": "model_info",
            "agent": agent,
            "model": model,
            "timestamp": time.time(),
            **kwargs
        }
        self._emit_event(event, label="模型信息事件")

    def _report_done_event(self, result_data: dict):
        event = {
            "type": "done",
            **result_data
        }
        self._emit_event(event, label="完成事件")

    def _report_thinking(self, agent: str, message: str, **kwargs):
        """增强的思考事件，支持推理步骤和置信度"""
        event = {
            "type": "thinking",
            "agent": agent,
            "message": message,
            "timestamp": time.time(),
            **kwargs
        }
        self._emit_event(event, label="思考事件")

    def _report_test_results(self, test_results: dict[str, Any]):
        """测试结果事件"""
        event = {
            "type": "test_results",
            "timestamp": time.time(),
            **test_results
        }
        self._emit_event(event, label="测试结果事件")

    def _report_validation_results(self, validation_results: dict[str, Any]):
        """验证结果事件"""
        event = {
            "type": "validation_results",
            "timestamp": time.time(),
            **validation_results
        }
        self._emit_event(event, label="验证结果事件")

    def _report_cost_update(self, cost_data: dict[str, Any]):
        """成本更新事件"""
        event = {
            "type": "cost_update",
            "timestamp": time.time(),
            **cost_data
        }
        self._emit_event(event, label="成本更新事件")

    def _report_performance_metrics(self, metrics: dict[str, Any]):
        """性能指标事件"""
        event = {
            "type": "performance_metrics",
            "timestamp": time.time(),
            **metrics
        }
        self._emit_event(event, label="性能指标事件")

    def _report_warning(self, message: str, code: str = "", **kwargs):
        """警告事件

        P2 充实：之前此方法存在但无人调用，现在补到 orchestrator_files.py
        和 orchestrator_testing.py 的 warnings.append() 位置。
        前端 useAgentStreaming.js case 'warning' 期望 data.message + data.code。
        """
        event = {
            "type": "warning",
            "message": message,
            "code": code,
            "timestamp": time.time(),
            **kwargs
        }
        self._emit_event(event, label="警告事件")

    def _report_file_rejected(self, file_path: str, reason: str = "", **kwargs):
        """文件被拒绝事件（用户在 HITL 审批中拒绝）

        P2 充实：之前前端 case 'file_rejected' 永不触发，因为后端没发这个事件。
        现在补到 orchestrator_files.py 433（_wait_for_approval 返回 False 时）。
        前端 useAgentStreaming.js case 'file_rejected' 期望 data.data?.file_path。
        """
        event = {
            "type": "file_rejected",
            "data": {
                "file_path": file_path,
                "reason": reason,
            },
            "timestamp": time.time(),
            **kwargs
        }
        self._emit_event(event, label="文件拒绝事件")

    def _report_step_detail(self, description: str, category: str = "执行步骤", **kwargs):
        """细粒度执行步骤事件

        P2 充实：前端 case 'step_detail' 之前永不触发，因为后端没发这个事件。
        现在补到 spec_first_generate.py 的关键 sub-step 位置（spec 生成、
        跨文件验证、最终验证等），让前端 addDetail 面板能看到步骤。
        前端 useAgentStreaming.js case 'step_detail' 期望 data.description + data.category。
        """
        event = {
            "type": "step_detail",
            "description": description,
            "category": category,
            "timestamp": time.time(),
            **kwargs
        }
        self._emit_event(event, label="步骤详情事件")

    def _emit_event(self, event: dict[str, Any], label: str = "事件", callback: Callable | None = None):
        """统一事件推送入口。

        所有 `_report_*` 方法共用此处的 callback 调用 + asyncio 任务管理逻辑，
        推送侧改动（超时/节流等）只需改这一处。`callback` 参数用于 `_report_progress`
        临时覆盖 `self.callback`（保持原有 `callback or self.callback` 语义）。
        """
        cb = callback or self.callback
        if not cb:
            return
        try:
            result = cb(json.dumps(event, ensure_ascii=False))
            if asyncio.iscoroutine(result):
                self._track_task(asyncio.create_task(result))
        except Exception as e:
            logger.error(f"{label}推送失败: {e}")

    def _update_phase(self, phase: str):
        self._current_phase = phase

    def _report_current_cost(self):
        """报告当前成本统计"""
        if hasattr(self, 'cost_tracker') and self.cost_tracker:
            cost_summary = self.cost_tracker.get_summary()
            self._report_cost_update(cost_summary)
            return cost_summary
        return None

    def _report_final_metrics(self):
        """报告最终性能指标"""
        if hasattr(self, '_start_time') and self._start_time:
            elapsed = time.time() - self._start_time
            files_count = len(getattr(self, 'generated_files', []))

            metrics = {
                "total_duration": round(elapsed, 1),
                "files_generated": files_count,
                "files_per_minute": round(files_count / (elapsed / 60), 1) if elapsed > 0 else 0,
                "avg_file_time": round(elapsed / files_count, 1) if files_count > 0 else 0,
                # llm_calls 取 CostTracker 的真实调用计数：此前读的
                # `_llm_call_count` 全库无维护点，恒 0。
                "llm_calls": self.cost_tracker.llm_calls if getattr(self, 'cost_tracker', None) else 0,
                "retry_count": getattr(self, '_retry_count', 0)
            }

            # 包含成本数据
            if hasattr(self, 'cost_tracker') and self.cost_tracker:
                metrics["cost"] = self.cost_tracker.get_summary()

            self._report_performance_metrics(metrics)
            return metrics
        return None

    @staticmethod
    def _estimate_complexity(content: str, file_type: str) -> dict[str, Any]:
        """估算代码复杂度"""
        lines = content.split('\n')
        line_count = len(lines)
        avg_line_length = sum(len(line) for line in lines) / line_count if line_count > 0 else 0

        # 简单的复杂度估算
        complexity_score = 0
        complexity_factors = []

        # 1. 行数复杂度
        if line_count > 500:
            complexity_score += 3
            complexity_factors.append("large_file")
        elif line_count > 200:
            complexity_score += 2
            complexity_factors.append("medium_file")
        elif line_count > 50:
            complexity_score += 1
            complexity_factors.append("small_file")

        # 2. 嵌套复杂度（检测缩进深度）
        max_indent = 0
        for line in lines:
            stripped = line.lstrip()
            if stripped:
                indent = len(line) - len(stripped)
                max_indent = max(max_indent, indent)
        if max_indent > 16:
            complexity_score += 2
            complexity_factors.append("deep_nesting")

        # 3. 函数/类数量
        import re
        func_count = len(re.findall(r'def \w+', content))
        class_count = len(re.findall(r'class \w+', content))
        if func_count > 20 or class_count > 5:
            complexity_score += 2
            complexity_factors.append("many_definitions")

        # 4. 注释比例
        comment_lines = sum(1 for line in lines if line.strip().startswith('#'))
        comment_ratio = comment_lines / line_count if line_count > 0 else 0
        if comment_ratio < 0.05:
            complexity_factors.append("low_comments")

        # 复杂度等级
        if complexity_score >= 5:
            level = "high"
        elif complexity_score >= 3:
            level = "medium"
        else:
            level = "low"

        return {
            "score": complexity_score,
            "level": level,
            "factors": complexity_factors,
            "line_count": line_count,
            "avg_line_length": round(avg_line_length, 1),
            "max_indent_depth": max_indent // 4,
            "function_count": func_count,
            "class_count": class_count
        }

    @staticmethod
    def _humanize_size(size_bytes: int) -> str:
        """将字节大小转换为人类可读格式"""
        for unit in ['B', 'KB', 'MB', 'GB']:
            if size_bytes < 1024:
                return f"{size_bytes:.1f} {unit}"
            size_bytes /= 1024
        return f"{size_bytes:.1f} TB"

    @staticmethod
    def _calculate_changes(old_content: str, new_content: str) -> dict[str, int]:
        """计算文件变更统计

        用 difflib 序列比对按真实行内容统计新增/删除。原实现用行数差
        （`len(new) - len(old)`）推算 removed，纯替换场景（删 10 行同时新增
        10 行）会得出 added=0、removed=0，与实际不符；行内容整体位移时
        modified 也会把未变的行算进去。
        """
        old_lines = old_content.split('\n') if old_content else []
        new_lines = new_content.split('\n') if new_content else []

        added = 0
        removed = 0
        modified = 0
        matcher = difflib.SequenceMatcher(None, old_lines, new_lines, autojunk=False)
        for tag, i1, i2, j1, j2 in matcher.get_opcodes():
            if tag == "replace":
                removed += i2 - i1
                added += j2 - j1
                modified += max(i2 - i1, j2 - j1)
            elif tag == "delete":
                removed += i2 - i1
            elif tag == "insert":
                added += j2 - j1

        return {
            "added": added,
            "removed": removed,
            "modified": modified,
            "total_old": len(old_lines),
            "total_new": len(new_lines)
        }
