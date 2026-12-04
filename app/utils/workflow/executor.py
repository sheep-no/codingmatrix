"""
Workflow Executor - 工作流执行器

核心执行引擎：
1. 拓扑排序确定执行顺序
2. 并发/串行执行节点
3. 错误隔离（单个失败不影响其他）
4. 超时控制
5. 资源清理
"""

import asyncio
import logging
import time
from collections import deque
from typing import Any, Callable, Dict, List, Optional, Set

from app.schema.workflow import TaskGraph, TaskNode, TaskStatus, TaskType
from app.utils.workflow.graph_validator import GraphValidator
from app.utils.workflow.node_types import (
    ChartGenerationNode,
    CodeExecutionNode,
    ConditionalNode,
    DataTransformNode,
    FileProcessingNode,
    HTTPRequestNode,
    HumanApprovalNode,
    LLMCallNode,
    TaskNodeBase,
    WebSearchNode,
)
from app.utils.workflow.node_types.base import NodeResult
from app.utils.workflow.node_types.chart_generation import cleanup_all_temp_files
from app.utils.workflow.result_aggregator import ResultAggregator
from app.utils.workflow.state_machine import WorkflowStateMachine

logger = logging.getLogger(__name__)


class WorkflowExecutorError(Exception):
    """工作流执行器异常"""
    pass


class NodeFactory:
    """节点工厂，根据类型创建节点实例"""

    _NODE_CLASSES = {
        TaskType.WEB_SEARCH: WebSearchNode,
        TaskType.CODE_EXECUTION: CodeExecutionNode,
        TaskType.CHART_GENERATION: ChartGenerationNode,
        TaskType.FILE_PROCESSING: FileProcessingNode,
        TaskType.LLM_CALL: LLMCallNode,
        TaskType.CONDITIONAL: ConditionalNode,
        TaskType.HUMAN_APPROVAL: HumanApprovalNode,
        TaskType.HTTP_REQUEST: HTTPRequestNode,
        TaskType.DATA_TRANSFORM: DataTransformNode,
    }

    @classmethod
    def create(cls, node: TaskNode) -> TaskNodeBase:
        """创建节点实例"""
        node_class = cls._NODE_CLASSES.get(node.type)
        if node_class is None:
            raise WorkflowExecutorError(f"Unsupported node type: {node.type}")
        return node_class(node_id=node.id, params=node.params)


class WorkflowExecutor:
    """
    工作流执行器

    核心功能：
    - 任务图验证
    - 拓扑排序执行
    - 并发执行（独立节点）
    - 错误隔离
    - 超时控制
    - 重试机制
    - 资源限制
    - 资源清理
    """

    # 8C8G 环境资源限制
    MAX_CONCURRENT_NODES = 4
    MAX_NODE_MEMORY_MB = 512
    NODE_TIMEOUT = 300
    WORKFLOW_TIMEOUT = 1800

    def __init__(
        self,
        task_graph: TaskGraph,
        timeout: int = None,
        node_timeout: int = None,
        max_concurrent: int = None,
        approval_callback: Optional[Callable] = None,
    ):
        """
        初始化执行器

        Args:
            task_graph: 任务图
            timeout: 工作流超时（秒）
            node_timeout: 节点超时（秒）
            max_concurrent: 最大并发数
            approval_callback: 人工审批回调
        """
        self.task_graph = task_graph
        self.timeout = timeout or self.WORKFLOW_TIMEOUT
        self.node_timeout = node_timeout or self.NODE_TIMEOUT
        self.max_concurrent = min(max_concurrent or self.MAX_CONCURRENT_NODES, self.MAX_CONCURRENT_NODES)
        self._approval_callback = approval_callback

        self._validator = GraphValidator()
        self._state_machine: Optional[WorkflowStateMachine] = None
        self._aggregator: Optional[ResultAggregator] = None
        self._running_tasks: Dict[str, asyncio.Task] = {}
        self._node_started_at: Dict[str, float] = {}
        self._cancel_event: Optional[asyncio.Event] = None
        self._cleanup_callbacks: List[Callable] = []

        self._node_map: Dict[str, TaskNode] = {node.id: node for node in task_graph.nodes}

        self._cleanup_callbacks.append(cleanup_all_temp_files)

    def validate(self) -> None:
        """
        验证任务图

        Raises:
            GraphValidationError: 验证失败
        """
        self._validator.validate_or_raise(self.task_graph)

    def _compute_topological_order(self) -> List[str]:
        """
        计算拓扑排序

        Returns:
            节点 ID 列表（按执行顺序）
        """
        in_degree: Dict[str, int] = {node.id: 0 for node in self.task_graph.nodes}
        adjacency: Dict[str, List[str]] = {node.id: [] for node in self.task_graph.nodes}

        for node in self.task_graph.nodes:
            for dep_id in node.depends_on:
                adjacency[dep_id].append(node.id)
                in_degree[node.id] += 1

        queue = deque([node_id for node_id, degree in in_degree.items() if degree == 0])
        result = []

        while queue:
            current = queue.popleft()
            result.append(current)

            for neighbor in adjacency[current]:
                in_degree[neighbor] -= 1
                if in_degree[neighbor] == 0:
                    queue.append(neighbor)

        return result

    def _get_executable_nodes(
        self,
        completed: Set[str],
        failed: Set[str],
        running: Set[str],
        skipped: Optional[Set[str]] = None,
    ) -> List[str]:
        """
        获取可执行的节点

        条件：
        1. 未完成
        2. 未运行
        3. 所有依赖都已完成

        Args:
            completed: 已完成的节点
            failed: 失败的节点
            running: 正在运行的节点
            skipped: 已跳过的节点（条件分支未选中）

        Returns:
            可执行节点列表
        """
        skipped = skipped or set()
        executable = []

        for node in self.task_graph.nodes:
            # failed 节点必须排除，否则会被反复调度并触发状态机异常
            if (
                node.id in completed
                or node.id in failed
                or node.id in running
                or node.id in skipped
            ):
                continue

            deps_completed = all(dep in completed for dep in node.depends_on)
            if deps_completed:
                executable.append(node.id)

        return executable

    def _select_branch_path(self, result: NodeResult) -> Optional[List[str]]:
        """从条件节点结果中取出本次选中的分支节点列表"""
        value = None
        if isinstance(result.metadata, dict):
            value = result.metadata.get("branch_path")
        if value is None and isinstance(result.data, dict):
            value = result.data.get("branch_path")
        return value if isinstance(value, list) else None

    def _compute_skip_nodes(
        self,
        conditional_id: str,
        branch_path: List[str],
        skipped: Set[str],
    ) -> List[str]:
        """
        计算条件节点未选中分支及下游需要跳过的节点。

        条件节点通过 branch_path 声明本次选中的分支目标；未选中的已声明目标
        不应执行。任一依赖被跳过的节点同样无法执行（依赖永不完成），需要
        一并跳过，否则残留的 pending 节点会让工作流永远无法收尾。
        """
        node = self._node_map.get(conditional_id)
        if node is None:
            return []

        params = node.params or {}
        declared = set(params.get("true_branch") or []) | set(params.get("false_branch") or [])
        if not declared:
            return []

        skipped_now = set(skipped)
        excluded = declared - set(branch_path)

        to_skip: List[str] = []
        for node_id in self._compute_topological_order():
            if node_id == conditional_id or node_id in skipped_now:
                continue
            if self._state_machine.get_node_status(node_id) != TaskStatus.PENDING:
                continue

            child = self._node_map[node_id]
            if node_id in excluded or any(dep in skipped_now for dep in child.depends_on):
                skipped_now.add(node_id)
                to_skip.append(node_id)

        return to_skip

    def _apply_conditional_branches(
        self,
        conditional_id: str,
        result: NodeResult,
        skipped: Set[str],
        on_node_skip: Optional[Callable[[str], None]],
    ) -> None:
        """条件节点完成后，跳过未选中分支及其下游节点"""
        branch_path = self._select_branch_path(result)
        if branch_path is None:
            return

        reason = "Conditional branch not taken"
        for node_id in self._compute_skip_nodes(conditional_id, branch_path, skipped):
            self._state_machine.skip_node(node_id, reason)
            skipped.add(node_id)
            self._aggregator.record_skipped(node_id, reason)
            if on_node_skip:
                on_node_skip(node_id)

    async def _execute_node(
        self,
        node_id: str,
        context: Dict[str, Any],
        cancel_event: asyncio.Event,
    ) -> NodeResult:
        """
        执行单个节点（支持重试机制）

        Args:
            node_id: 节点 ID
            context: 执行上下文
            cancel_event: 取消事件

        Returns:
            节点执行结果
        """
        try:
            task_node = self._node_map.get(node_id)
            if task_node is None:
                return NodeResult.error_result(error=f"Node {node_id} not found")

            node_instance = NodeFactory.create(task_node)

            # 设置审批回调（如果是人工审批节点）
            if task_node.type == TaskType.HUMAN_APPROVAL and self._approval_callback:
                node_instance.set_approval_callback(self._approval_callback)

            errors = node_instance.validate_params()
            if errors:
                return NodeResult.error_result(
                    error=f"Invalid params: {', '.join(errors)}"
                )

            # 重试配置
            retry_config = task_node.retry
            max_retries = retry_config.max_retries if retry_config else 0
            retry_delay = retry_config.retry_delay if retry_config else 1.0
            backoff_factor = retry_config.backoff_factor if retry_config else 2.0
            on_failure = task_node.on_failure if hasattr(task_node, 'on_failure') else "fail"

            last_error = None
            for attempt in range(max_retries + 1):
                if cancel_event.is_set():
                    return NodeResult.error_result(error="Execution cancelled")

                if attempt > 0:
                    delay = retry_delay * (backoff_factor ** (attempt - 1))
                    logger.info(f"[{node_id}] 重试 {attempt}/{max_retries} | 等待 {delay:.1f}s")
                    await asyncio.sleep(delay)

                logger.info(f"[{node_id}] 开始执行" + (f" (尝试 {attempt + 1}/{max_retries + 1})" if attempt > 0 else ""))

                try:
                    async with asyncio.timeout(self.node_timeout):
                        result = await node_instance.execute(context)

                        if result.success:
                            if attempt > 0:
                                logger.info(f"[{node_id}] 重试成功")
                            return result

                        last_error = result.error
                        if attempt < max_retries:
                            logger.warning(f"[{node_id}] 执行失败: {last_error}，将重试")

                except asyncio.TimeoutError:
                    last_error = f"Node execution timeout after {self.node_timeout} seconds"
                    if attempt < max_retries:
                        logger.warning(f"[{node_id}] {last_error}，将重试")

                except Exception as e:
                    last_error = f"Node execution error: {str(e)}"
                    if attempt < max_retries:
                        logger.warning(f"[{node_id}] {last_error}，将重试")

            # 所有重试都失败
            if on_failure == "skip":
                logger.info(f"[{node_id}] 跳过失败节点")
                return NodeResult.success_result(
                    data={"skipped": True, "reason": last_error},
                    metadata={"skipped": True, "skip_reason": "failure"}
                )
            else:
                return NodeResult.error_result(error=last_error)

        except Exception as e:
            error_msg = f"Node execution error: {str(e)}"
            logger.error(f"[{node_id}] {error_msg}")
            return NodeResult.error_result(error=error_msg)

    async def execute(
        self,
        on_node_start: Callable[[str], None] = None,
        on_node_complete: Callable[[str, NodeResult], None] = None,
        on_workflow_complete: Callable[[Dict], None] = None,
        on_node_skip: Callable[[str], None] = None,
    ) -> Dict[str, Any]:
        """
        执行工作流

        Args:
            on_node_start: 节点开始回调
            on_node_complete: 节点完成回调
            on_workflow_complete: 工作流完成回调
            on_node_skip: 节点被跳过回调（条件分支未选中）

        Returns:
            执行结果字典
        """
        self.validate()

        workflow_id = self.task_graph.workflow_id
        self._state_machine = WorkflowStateMachine(
            workflow_id, self.task_graph, self.timeout
        )
        self._aggregator = ResultAggregator(workflow_id, self.task_graph)
        self._cancel_event = asyncio.Event()
        self._node_started_at = {}

        self._state_machine.start_workflow()

        completed: Set[str] = set()
        failed: Set[str] = set()
        running: Set[str] = set()
        skipped: Set[str] = set()

        topological_order = self._compute_topological_order()

        logger.info(f"[{workflow_id}] 开始执行 | 节点数: {len(topological_order)}")

        try:
            while not self._state_machine.is_workflow_complete():
                if self._cancel_event.is_set():
                    # 主动取消时把状态机落定为 CANCELLED，否则执行已停止
                    # 但返回的 status 仍是 running
                    self._state_machine.cancel_workflow("Cancelled")
                    break

                if self._state_machine.check_timeout():
                    logger.warning(f"[{workflow_id}] 工作流超时")
                    self._state_machine.cancel_workflow("Workflow timeout")
                    break

                executable = self._get_executable_nodes(completed, failed, running, skipped)

                if not executable and not running:
                    if failed:
                        logger.info(f"[{workflow_id}] 无法继续执行（失败节点阻塞）")
                    break

                while executable and len(running) < self.max_concurrent:
                    node_id = executable.pop(0)
                    running.add(node_id)

                    self._state_machine.start_node(node_id)
                    if on_node_start:
                        on_node_start(node_id)

                    context = self._aggregator.get_context(node_id)

                    task = asyncio.create_task(
                        self._execute_node(node_id, context, self._cancel_event)
                    )
                    self._running_tasks[node_id] = task
                    self._node_started_at[node_id] = time.monotonic()

                # 走到这里时 running 必非空：可执行节点会在上面的 while 中至少加入一个
                if running:  # pragma: no branch
                    done, pending = await asyncio.wait(
                        self._running_tasks.values(),
                        return_when=asyncio.FIRST_COMPLETED,
                    )

                    for task in done:
                        # task 必然取自 _running_tasks.values()，直接反查即可
                        node_id = next(
                            (
                                nid
                                for nid, running_task in self._running_tasks.items()
                                if running_task is task
                            ),
                            None,
                        )

                        if node_id:  # pragma: no branch
                            if task.cancelled():
                                # 任务被 cancel() 主动取消，本次执行按取消收尾
                                self._running_tasks.pop(node_id, None)
                                self._node_started_at.pop(node_id, None)
                                running.discard(node_id)
                                continue
                            result = task.result()
                            self._running_tasks.pop(node_id)
                            running.remove(node_id)
                            started_at = self._node_started_at.pop(node_id, None)
                            if started_at is not None:
                                metadata = dict(getattr(result, "metadata", None) or {})
                                metadata["duration_seconds"] = round(
                                    time.monotonic() - started_at, 3
                                )
                                result.metadata = metadata

                            self._aggregator.record_result(node_id, result)

                            metadata = getattr(result, "metadata", None) or {}
                            if result.success and metadata.get("skipped"):
                                skipped.add(node_id)
                                self._state_machine.skip_node(
                                    node_id,
                                    (result.data or {}).get("reason")
                                    if isinstance(result.data, dict)
                                    else metadata.get("skip_reason"),
                                )
                            elif result.success:
                                completed.add(node_id)
                                self._state_machine.complete_node(node_id, result.data)
                                if self._node_map[node_id].type == TaskType.CONDITIONAL:
                                    self._apply_conditional_branches(
                                        node_id, result, skipped, on_node_skip
                                    )
                            else:
                                failed.add(node_id)
                                self._state_machine.fail_node(node_id, result.error)

                            if on_node_complete:
                                on_node_complete(node_id, result)

                self._skip_blocked_descendants(skipped, failed, on_node_skip)
                await asyncio.sleep(0.01)

        except asyncio.CancelledError:
            logger.info(f"[{workflow_id}] 工作流被取消")
            # cancel() 可能已把状态机落定为 CANCELLED，重复调用会因终态抛错
            if not self._state_machine.is_workflow_complete():
                self._state_machine.cancel_workflow("User cancelled")
            for task in self._running_tasks.values():
                task.cancel()
        finally:
            await self._cleanup()

        summary = self._aggregator.get_workflow_summary()

        if on_workflow_complete:
            on_workflow_complete(summary)

        return {
            "workflow_id": workflow_id,
            "status": self._state_machine.get_status().value,
            "summary": summary,
        }

    def _skip_blocked_descendants(
        self,
        skipped: Set[str],
        failed: Set[str],
        on_node_skip: Optional[Callable[[str], None]],
    ) -> None:
        """跳过依赖已跳过或已失败节点的下游节点，避免残留 pending。"""
        blocked = skipped | failed
        if not blocked:
            return

        for node_id in self._compute_topological_order():
            if self._state_machine.get_node_status(node_id) != TaskStatus.PENDING:
                continue
            node = self._node_map[node_id]
            if not any(dep in blocked for dep in node.depends_on):
                continue
            reason = "Dependency skipped or failed"
            self._state_machine.skip_node(node_id, reason)
            skipped.add(node_id)
            self._aggregator.record_skipped(
                node_id, reason, skip_reason="dependency"
            )
            if on_node_skip:
                on_node_skip(node_id)

    async def _cleanup(self) -> None:
        """清理资源"""
        logger.info("执行资源清理")

        for callback in self._cleanup_callbacks:
            try:
                callback()
            except Exception as e:
                logger.error(f"Cleanup callback error: {e}")

        self._running_tasks.clear()

    def register_cleanup(self, callback: Callable) -> None:
        """
        注册清理回调

        Args:
            callback: 清理回调函数
        """
        self._cleanup_callbacks.append(callback)

    def cancel(self) -> None:
        """取消工作流执行"""
        if self._cancel_event:
            self._cancel_event.set()

        # 仅置位事件时，运行中的节点任务（LLM/HTTP 调用）会继续跑完，
        # 造成资源与计费泄漏，这里同步取消它们
        for task in self._running_tasks.values():
            if not task.done():
                task.cancel()

    def get_state_machine(self) -> Optional[WorkflowStateMachine]:
        """获取状态机"""
        return self._state_machine

    def get_aggregator(self) -> Optional[ResultAggregator]:
        """获取结果聚合器"""
        return self._aggregator
