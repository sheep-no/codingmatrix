"""
Workflow API - 临时工作流接口

API 端点：
- POST /api/v1/workflow/execute - 自然语言执行工作流（LLM 分解 -> 执行）
- POST /api/v1/workflow/{workflow_id}/execute - 直接执行已导入的工作流
- GET /api/v1/workflow/status/{workflow_id} - 获取工作流状态
- POST /api/v1/workflow/import - 导入工作流 JSON
- GET /api/v1/workflow/export/{workflow_id} - 导出工作流 JSON
- DELETE /api/v1/workflow/{workflow_id} - 删除工作流
- GET /api/v1/workflow/history - 获取工作流历史记录
"""

import asyncio
import json
import logging
import time
import uuid
from datetime import datetime
from typing import Optional

from fastapi import APIRouter, Depends, HTTPException, Query
from fastapi.responses import StreamingResponse
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.db.database import get_db
from app.db.models import WorkflowHistory
from app.schema.workflow import (
    TaskGraph,
    TaskStatus,
    TaskType,
    WorkflowErrorResponse,
    WorkflowRequest,
)
from app.utils.security import verify_token
from app.utils.workflow.executor import WorkflowExecutor
from app.utils.workflow.graph_validator import GraphValidator
from app.utils.workflow.task_decomposer import TaskDecomposer, TaskDecomposerError

logger = logging.getLogger(__name__)

_LEGACY_LLM_MODELS = {"gpt-3.5-turbo", "gpt-3.5-turbo-0125"}
_PLACEHOLDER_LLM_MODELS = {
    "default-model",
    "default_model",
    "model",
    "model-name",
    "model_name",
    "your-model",
    "your_model",
}


def _normalize_llm_node_models(task_graph: TaskGraph, fallback_model: str) -> None:
    """把分解器臆造的旧模型名替换为本次分解实际可用的模型。"""
    if not fallback_model:
        return
    for node in task_graph.nodes:
        if node.type != TaskType.LLM_CALL:
            continue
        params = node.params or {}
        model = params.get("model")
        normalized = str(model).strip().lower() if model else ""
        if not normalized or normalized in _LEGACY_LLM_MODELS or normalized in _PLACEHOLDER_LLM_MODELS:
            logger.info(
                "工作流节点 %s 的模型 %r 不在当前供应商能力内，改用 %s",
                node.id,
                model,
                fallback_model,
            )
            params["model"] = fallback_model
            node.params = params


router = APIRouter(prefix="/api/v1/workflow", tags=["workflow"])


_workflows = {}
_workflows_lock = asyncio.Lock()

_session_workflows = {}
_session_lock = asyncio.Lock()

_MAX_WORKFLOWS = 500  # 最大缓存工作流数
_MAX_SESSION_WORKFLOWS = 200  # 最大缓存会话工作流数

_WORKFLOW_TTL_SECONDS = 24 * 60 * 60  # 已完成工作流缓存的过期时间
_SESSION_WORKFLOW_TTL_SECONDS = 24 * 60 * 60  # 会话工作流缓存的过期时间


def _is_expired(record, now, ttl_seconds: int) -> bool:
    """记录是否已超过 TTL；缺时间戳或格式非法视为未过期，避免误删。"""
    updated_at = record.get("updated_at")
    if not updated_at:
        return False
    try:
        return (now - datetime.fromisoformat(updated_at)).total_seconds() > ttl_seconds
    except (TypeError, ValueError):
        return False


def _prune_expired(store, now, ttl_seconds: int, *, keep_running: bool = False) -> None:
    """清理超过 TTL 的缓存条目（调用方需持有对应锁）。"""
    expired = [
        key
        for key, record in store.items()
        if not (keep_running and record.get("status") == "running") and _is_expired(record, now, ttl_seconds)
    ]
    for key in expired:
        store.pop(key, None)


def _remember_session_workflow(user_id, session_id, record) -> None:
    """记录会话工作流：先清过期项，超限时淘汰最旧的会话（调用方需持有 _session_lock）。"""
    _prune_expired(_session_workflows, datetime.now(), _SESSION_WORKFLOW_TTL_SECONDS)
    if len(_session_workflows) >= _MAX_SESSION_WORKFLOWS:
        oldest_key = min(
            _session_workflows,
            key=lambda key: _session_workflows[key].get("updated_at", ""),
        )
        _session_workflows.pop(oldest_key, None)
    _session_workflows[(user_id, session_id)] = record


async def _drain_event_queue(event_queue: asyncio.Queue, timeout: float = 0.05):
    """从事件队列中耗尽所有事件"""
    while True:
        try:
            event = await asyncio.wait_for(event_queue.get(), timeout=timeout)
            yield event
        except asyncio.TimeoutError:
            break


async def _update_workflow_record(workflow_id: str, **fields) -> None:
    """更新运行态工作流记录，避免分解阶段轮询 404。"""
    async with _workflows_lock:
        record = _workflows.get(workflow_id)
        if record is None:
            return
        record.update(fields)
        record["updated_at"] = datetime.now().isoformat()


@router.post("/execute")
async def execute_workflow(
    request: WorkflowRequest,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    """
    执行临时工作流

    1. 使用 LLM 将自然语言请求分解为任务图
    2. 验证任务图
    3. 执行工作流
    4. 返回流式结果

    支持继续生成：
    - 如果提供了 session_id，会查找之前的工作流
    - 新请求会覆盖/修改之前的工作流
    """
    user_id = token.get("sub") or token.get("user_id")
    session_id = request.session_id

    history_record = None

    async def generate_events():
        nonlocal history_record
        workflow_id = f"wf_{uuid.uuid4().hex[:8]}"
        decompose_started = time.monotonic()
        try:
            previous_workflow = None
            if session_id:
                async with _session_lock:
                    # 会话键按用户隔离，避免同名字 session_id 读到他人历史请求
                    previous_workflow = _session_workflows.get((user_id, session_id))

            placeholder_graph = TaskGraph(workflow_id=workflow_id, nodes=[])
            async with _workflows_lock:
                _prune_expired(
                    _workflows,
                    datetime.now(),
                    _WORKFLOW_TTL_SECONDS,
                    keep_running=True,
                )
                _workflows[workflow_id] = {
                    "task_graph": placeholder_graph,
                    "request": request,
                    "user_id": user_id,
                    "status": "decomposing",
                    "updated_at": datetime.now().isoformat(),
                }

            yield (
                json.dumps(
                    {
                        "event": "workflow_started",
                        "workflow_id": workflow_id,
                        "status": "decomposing",
                        "session_id": session_id,
                        "is_continuation": previous_workflow is not None,
                        "timestamp": datetime.now().isoformat(),
                    }
                )
                + "\n"
            )

            if previous_workflow:
                previous_request = previous_workflow.get("request", "")
                yield (
                    json.dumps(
                        {
                            "event": "continuation_context",
                            "previous_request": previous_request,
                            "previous_workflow_id": previous_workflow.get("workflow_id"),
                            "message": "继续之前的工作流",
                            "timestamp": datetime.now().isoformat(),
                        }
                    )
                    + "\n"
                )

                modified_request = f"""【继续工作流】请在之前的工作流基础上进行修改/扩展。

之前的需求：
{previous_request}

新的/修改的需求：
{request.natural_language_request}

请根据新的需求，重新生成任务图。如果之前的任务仍然有效，保留它们。"""
                decompose_request = modified_request
            else:
                decompose_request = request.natural_language_request

            decomposer = TaskDecomposer()
            decompose_task = asyncio.create_task(decomposer.decompose(decompose_request))
            try:
                while True:
                    try:
                        task_graph = await asyncio.wait_for(asyncio.shield(decompose_task), timeout=10)
                        break
                    except asyncio.TimeoutError:
                        # 任务分解可能耗时超过反向代理的空闲超时；持续发心跳
                        # 让连接保持活跃，客户端会忽略该事件。
                        yield (
                            json.dumps(
                                {
                                    "event": "heartbeat",
                                    "workflow_id": workflow_id,
                                    "stage": "decomposing",
                                    "elapsed_seconds": round(
                                        time.monotonic() - decompose_started, 1
                                    ),
                                    "message": "正在分析需求并生成任务图",
                                    "timestamp": datetime.now().isoformat(),
                                }
                            )
                            + "\n"
                        )
            finally:
                if not decompose_task.done():
                    decompose_task.cancel()

            task_graph.workflow_id = workflow_id
            _normalize_llm_node_models(task_graph, getattr(decomposer, "model", ""))
            validator = GraphValidator()
            is_valid, errors = validator.validate(task_graph)

            if not is_valid:
                error_response = WorkflowErrorResponse(
                    error="invalid_task_graph",
                    message=f"任务图验证失败: {', '.join(errors)}",
                    workflow_id=task_graph.workflow_id,
                )
                yield (
                    json.dumps(
                        {
                            "event": "workflow_error",
                            "error": error_response.error,
                            "message": error_response.message,
                            "workflow_id": task_graph.workflow_id,
                            "timestamp": datetime.now().isoformat(),
                        }
                    )
                    + "\n"
                )
                await _update_workflow_record(
                    workflow_id,
                    status="failed",
                    error=error_response.message,
                )
                return

            async with _workflows_lock:
                _prune_expired(_workflows, datetime.now(), _WORKFLOW_TTL_SECONDS, keep_running=True)
                # 超过限制时淘汰最旧的工作流
                if len(_workflows) >= _MAX_WORKFLOWS:
                    oldest_key = next(iter(_workflows))
                    _workflows.pop(oldest_key, None)
                _workflows[task_graph.workflow_id] = {
                    "task_graph": task_graph,
                    "request": request,
                    "user_id": user_id,
                    "updated_at": datetime.now().isoformat(),
                }

            yield (
                json.dumps(
                    {
                        "event": "task_graph_generated",
                        "workflow_id": task_graph.workflow_id,
                        "nodes": [
                            {
                                "id": node.id,
                                "type": node.type.value,
                                "params": node.params,
                                "depends_on": node.depends_on,
                            }
                            for node in task_graph.nodes
                        ],
                        "timestamp": datetime.now().isoformat(),
                    }
                )
                + "\n"
            )

            if request.export_workflow:
                yield (
                    json.dumps(
                        {
                            "event": "workflow_exported",
                            "workflow_id": task_graph.workflow_id,
                            "export_data": task_graph.model_dump()
                            if hasattr(task_graph, "model_dump")
                            else {
                                "workflow_id": task_graph.workflow_id,
                                "version": task_graph.version,
                                "nodes": [
                                    {
                                        "id": node.id,
                                        "type": node.type.value,
                                        "params": node.params,
                                        "depends_on": node.depends_on,
                                    }
                                    for node in task_graph.nodes
                                ],
                            },
                            "timestamp": datetime.now().isoformat(),
                        }
                    )
                    + "\n"
                )

            executor = WorkflowExecutor(
                task_graph=task_graph,
                timeout=request.timeout,
                node_timeout=min(300, request.timeout // 2),
                max_concurrent=3,
            )
            async with _workflows_lock:
                _workflows[task_graph.workflow_id]["executor"] = executor
                _workflows[task_graph.workflow_id]["status"] = "running"
                _workflows[task_graph.workflow_id]["updated_at"] = datetime.now().isoformat()

            event_queue = asyncio.Queue()

            def on_node_start(node_id: str):
                for node in task_graph.nodes:
                    if node.id == node_id:
                        node.status = TaskStatus.RUNNING
                event_queue.put_nowait(
                    json.dumps(
                        {
                            "event": "node_started",
                            "node_id": node_id,
                            "timestamp": datetime.now().isoformat(),
                        }
                    )
                    + "\n"
                )

            def on_node_complete(node_id: str, result):
                metadata = getattr(result, "metadata", None) or {}
                skipped = bool(metadata.get("skipped"))
                reason = None
                for node in task_graph.nodes:
                    if node.id == node_id:
                        if skipped:
                            node.status = TaskStatus.SKIPPED
                            node.result = getattr(result, "data", None)
                            node.error = None
                        elif getattr(result, "success", True):
                            node.status = TaskStatus.COMPLETED
                            node.result = getattr(result, "data", None)
                            node.error = None
                        else:
                            node.status = TaskStatus.FAILED
                            node.result = getattr(result, "data", None)
                            node.error = getattr(result, "error", None)
                data = getattr(result, "data", None)
                if skipped and isinstance(data, dict):
                    reason = data.get("reason")
                event_data = {
                    "event": "node_completed",
                    "node_id": node_id,
                    "success": False if skipped else getattr(result, "success", True),
                    "timestamp": datetime.now().isoformat(),
                }
                if data:
                    event_data["data"] = data
                if getattr(result, "error", None):
                    event_data["error"] = result.error
                if skipped:
                    event_data["skipped"] = True
                    event_data["reason"] = reason
                if metadata.get("duration_seconds") is not None:
                    event_data["duration_seconds"] = metadata["duration_seconds"]
                if metadata.get("degraded"):
                    # 搜索降级也算节点完成，但不能让界面显示 100%/成功；
                    # 单独透出 degraded 供前端降级展示。
                    event_data["degraded"] = True
                event_queue.put_nowait(json.dumps(event_data) + "\n")

            def on_node_skip(node_id: str):
                for node in task_graph.nodes:
                    if node.id == node_id:
                        node.status = TaskStatus.SKIPPED
                event_queue.put_nowait(
                    json.dumps(
                        {
                            "event": "node_skipped",
                            "node_id": node_id,
                            "duration_seconds": 0,
                            "timestamp": datetime.now().isoformat(),
                        }
                    )
                    + "\n"
                )

            executor_task = asyncio.create_task(
                executor.execute(
                    on_node_start=on_node_start,
                    on_node_complete=on_node_complete,
                    on_node_skip=on_node_skip,
                )
            )

            def record_terminal(task):
                record = _workflows.get(task_graph.workflow_id)
                if record is not None and record.get("executor") is executor:
                    if task.cancelled():
                        record["status"] = "cancelled"
                    elif task.exception() is not None:
                        record["status"] = "failed"
                    else:
                        record["status"] = task.result()["status"]
                    record["updated_at"] = datetime.now().isoformat()

            executor_task.add_done_callback(record_terminal)

            try:
                async for event in _drain_event_queue(event_queue):
                    yield event

                while not executor_task.done():
                    async for event in _drain_event_queue(event_queue):
                        yield event
                    await asyncio.sleep(0.05)

                async for event in _drain_event_queue(event_queue):
                    yield event

                result = await executor_task
                async with _workflows_lock:
                    _workflows[task_graph.workflow_id]["status"] = result["status"]
                    _workflows[task_graph.workflow_id]["updated_at"] = datetime.now().isoformat()

                yield (
                    json.dumps(
                        {
                            "event": "workflow_completed",
                            "workflow_id": task_graph.workflow_id,
                            "status": result["status"],
                            "summary": result["summary"],
                            "session_id": session_id,
                            "timestamp": datetime.now().isoformat(),
                        }
                    )
                    + "\n"
                )
            finally:
                # 客户端断开（generator 关闭）时取消仍在运行的执行，
                # 否则 LLM/节点会在后台继续跑完
                if not executor_task.done():
                    executor.cancel()
                    executor_task.cancel()

            try:
                history_record = WorkflowHistory(
                    workflow_id=task_graph.workflow_id,
                    user_id=user_id,
                    request=request.natural_language_request,
                    task_graph=task_graph.model_dump()
                    if hasattr(task_graph, "model_dump")
                    else {
                        "workflow_id": task_graph.workflow_id,
                        "nodes": [
                            {"id": n.id, "type": n.type.value, "params": n.params, "depends_on": n.depends_on}
                            for n in task_graph.nodes
                        ],
                    },
                    status=result["status"],
                    nodes_count=len(task_graph.nodes),
                    completed_nodes=result.get("summary", {}).get("completed_nodes", 0),
                    result_summary=json.dumps(result.get("summary", {}), ensure_ascii=False)[:1000],
                )
                db.add(history_record)
                await db.commit()
                logger.info(f"工作流历史记录已保存: {task_graph.workflow_id}")
            except Exception as e:
                logger.error(f"保存工作流历史记录失败: {e}")

            if session_id:
                async with _session_lock:
                    _remember_session_workflow(
                        user_id,
                        session_id,
                        {
                            "workflow_id": task_graph.workflow_id,
                            "request": request.natural_language_request,
                            "task_graph": task_graph.model_dump() if hasattr(task_graph, "model_dump") else None,
                            "user_id": user_id,
                            "updated_at": datetime.now().isoformat(),
                        },
                    )

        except TaskDecomposerError as e:
            logger.error(f"任务分解失败: {e}")
            await _update_workflow_record(
                workflow_id,
                status="failed",
                error="任务分解失败",
            )
            yield (
                json.dumps(
                    {
                        "event": "workflow_error",
                        "error": "decomposition_failed",
                        "message": "任务分解失败，请检查输入后重试",
                        "workflow_id": workflow_id,
                        "timestamp": datetime.now().isoformat(),
                    }
                )
                + "\n"
            )
        except Exception as e:
            logger.error(f"工作流执行失败: {e}", exc_info=True)
            await _update_workflow_record(
                workflow_id,
                status="failed",
                error="工作流执行失败",
            )
            yield (
                json.dumps(
                    {
                        "event": "workflow_error",
                        "error": "execution_failed",
                        "message": "工作流执行失败，请稍后重试",
                        "workflow_id": workflow_id,
                        "timestamp": datetime.now().isoformat(),
                    }
                )
                + "\n"
            )

    return StreamingResponse(
        generate_events(),
        # 预览网关会完整缓冲 NDJSON，直到响应结束才返回首个字节；
        # 使用 SSE 内容类型可被网关识别为长连接，响应体仍为逐行 JSON。
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


def _status_from_live_cache(workflow_id: str, workflow_data: dict) -> dict:
    task_graph = workflow_data["task_graph"]
    aggregator = workflow_data.get("aggregator")
    executor = workflow_data.get("executor")
    if aggregator is None and executor is not None:
        aggregator = executor.get_aggregator()
    results = aggregator.get_all_results() if aggregator else {}

    return {
        "workflow_id": workflow_id,
        "status": workflow_data.get("status", "unknown"),
        "task_graph": {
            "workflow_id": task_graph.workflow_id,
            "version": task_graph.version,
            "nodes": [
                {
                    "id": node.id,
                    "type": node.type.value,
                    "params": node.params,
                    "depends_on": node.depends_on,
                    "status": (
                        (
                            "skipped"
                            if (getattr(results[node.id], "metadata", None) or {}).get("skipped")
                            else ("completed" if results[node.id].success else "failed")
                        )
                        if node.id in results
                        else node.status.value
                    ),
                    "result": results[node.id].data if node.id in results else None,
                    "error": results[node.id].error if node.id in results else None,
                }
                for node in task_graph.nodes
            ],
        },
        "summary": aggregator.get_workflow_summary() if aggregator else None,
    }


def _parse_result_summary(value):
    if isinstance(value, dict):
        return value
    if not value:
        return None
    try:
        parsed = json.loads(value)
    except (TypeError, ValueError):
        return None
    return parsed if isinstance(parsed, dict) else None


def _effective_history_status(status, summary) -> str:
    """Use execution counts to correct legacy records saved as completed with zero successes."""
    summary = _parse_result_summary(summary)
    if status != "completed" or summary is None:
        return status

    successful = summary.get("successful_nodes", summary.get("completed_nodes"))
    failed = int(summary.get("failed_nodes") or 0)
    skipped = int(summary.get("skipped_nodes") or 0)

    if failed > 0:
        return "failed"
    if successful is not None and int(successful) == 0:
        return "skipped" if skipped > 0 else "failed"
    return status


async def _status_from_history(db: AsyncSession, workflow_id: str, user_id: str) -> Optional[dict]:
    result = await db.execute(
        select(WorkflowHistory)
        .where(WorkflowHistory.workflow_id == workflow_id)
        .where(WorkflowHistory.user_id == user_id)
    )
    record = result.scalars().first()
    if record is None:
        return None

    summary = _parse_result_summary(record.result_summary)
    if record.result_summary and summary is None:
        logger.warning("工作流历史结果摘要无法解析: %s", workflow_id)

    effective_status = _effective_history_status(record.status, summary)
    graph = record.task_graph or {}
    nodes = []
    for node in graph.get("nodes", []):
        node_status = node.get("status") or "pending"
        if effective_status == "completed" and node_status not in {"failed", "skipped"}:
            node_status = "completed"
        nodes.append(
            {
                "id": node.get("id"),
                "type": node.get("type"),
                "params": node.get("params") or {},
                "depends_on": node.get("depends_on") or [],
                "status": node_status,
                "result": node.get("result"),
                "error": node.get("error"),
            }
        )

    return {
        "workflow_id": workflow_id,
        "status": effective_status,
        "task_graph": {
            "workflow_id": graph.get("workflow_id") or workflow_id,
            "version": graph.get("version") or "1.0",
            "nodes": nodes,
        },
        "summary": summary,
        "source": "history",
        "updated_at": record.updated_at.isoformat() if record.updated_at else None,
    }


@router.get("/status/{workflow_id}")
async def get_workflow_status(
    workflow_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    """
    获取工作流状态

    Args:
        workflow_id: 工作流 ID
    """
    user_id = token.get("sub") or token.get("user_id")
    async with _workflows_lock:
        workflow_data = _workflows.get(workflow_id)
        if workflow_data is not None:
            if str(workflow_data.get("user_id")) != str(user_id):
                raise HTTPException(status_code=404, detail="Workflow not found")
            return _status_from_live_cache(workflow_id, workflow_data)

    persisted = await _status_from_history(db, workflow_id, str(user_id))
    if persisted is not None:
        return persisted
    raise HTTPException(
        status_code=404,
        detail="工作流状态不存在或已超过 24 小时保留期，请从工作流历史中重新查看",
    )


@router.post("/import")
async def import_workflow(
    task_graph: TaskGraph,
    token: dict = Depends(verify_token),
):
    """
    导入工作流 JSON

    Args:
        task_graph: 任务图
    """
    user_id = token.get("sub") or token.get("user_id")

    validator = GraphValidator()
    # 导入的是外部 JSON，额外校验各节点 params 的必填项与取值
    is_valid, errors = validator.validate(task_graph, check_semantics=True)

    if not is_valid:
        logger.warning(f"工作流验证失败 | user_id={user_id} | errors={errors}")
        raise HTTPException(status_code=400, detail="任务图验证失败，请检查工作流定义")

    # 空节点导入是无效的：前端会看到“导入成功”却没有任何画布节点。
    # 在写入运行态前直接拒绝，让调用方明确知道文件里没有可用节点。
    if not task_graph.nodes:
        raise HTTPException(status_code=400, detail="工作流文件里没有节点，无法导入")

    workflow_id = task_graph.workflow_id
    async with _workflows_lock:
        _prune_expired(_workflows, datetime.now(), _WORKFLOW_TTL_SECONDS, keep_running=True)
        _workflows[workflow_id] = {
            "task_graph": task_graph,
            "request": None,
            "user_id": user_id,
            "updated_at": datetime.now().isoformat(),
        }

    return {
        "workflow_id": workflow_id,
        "status": "imported",
        "node_count": len(task_graph.nodes),
        "nodes": [node.model_dump(mode="json") for node in task_graph.nodes],
        "message": "工作流导入成功",
    }


@router.post("/{workflow_id}/execute")
async def execute_imported_workflow(
    workflow_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    """
    直接执行已导入的工作流

    不需要自然语言分解，直接执行已存在的任务图
    """
    user_id = token.get("sub") or token.get("user_id")
    history_record = None

    async with _workflows_lock:
        if workflow_id not in _workflows:
            raise HTTPException(status_code=404, detail="Workflow not found")
        workflow_data = _workflows[workflow_id]
        if workflow_data.get("user_id") != user_id:
            raise HTTPException(status_code=403, detail="无权执行此工作流")
        task_graph = workflow_data["task_graph"]

    async def generate_events():
        nonlocal history_record
        try:
            yield (
                json.dumps(
                    {
                        "event": "workflow_started",
                        "workflow_id": workflow_id,
                        "session_id": None,
                        "is_continuation": False,
                        "timestamp": datetime.now().isoformat(),
                    }
                )
                + "\n"
            )

            executor = WorkflowExecutor(
                task_graph=task_graph,
                timeout=task_graph.timeout if hasattr(task_graph, "timeout") else 3600,
                node_timeout=300,
                max_concurrent=3,
            )

            def _mark_running():
                record = _workflows.get(workflow_id)
                if record is not None:
                    record["executor"] = executor
                    record["status"] = "running"
                    record["updated_at"] = datetime.now().isoformat()

            async with _workflows_lock:
                _mark_running()

            event_queue = asyncio.Queue()

            def on_node_start(node_id: str):
                for node in task_graph.nodes:
                    if node.id == node_id:
                        node.status = TaskStatus.RUNNING
                event_queue.put_nowait(
                    json.dumps(
                        {
                            "event": "node_started",
                            "node_id": node_id,
                            "timestamp": datetime.now().isoformat(),
                        }
                    )
                    + "\n"
                )

            def on_node_complete(node_id: str, result):
                metadata = getattr(result, "metadata", None) or {}
                skipped = bool(metadata.get("skipped"))
                reason = None
                for node in task_graph.nodes:
                    if node.id == node_id:
                        if skipped:
                            node.status = TaskStatus.SKIPPED
                            node.result = getattr(result, "data", None)
                            node.error = None
                        elif getattr(result, "success", True):
                            node.status = TaskStatus.COMPLETED
                            node.result = getattr(result, "data", None)
                            node.error = None
                        else:
                            node.status = TaskStatus.FAILED
                            node.result = getattr(result, "data", None)
                            node.error = getattr(result, "error", None)
                data = getattr(result, "data", None)
                if skipped and isinstance(data, dict):
                    reason = data.get("reason")
                event_data = {
                    "event": "node_completed",
                    "node_id": node_id,
                    "success": False if skipped else getattr(result, "success", True),
                    "timestamp": datetime.now().isoformat(),
                }
                if data:
                    event_data["data"] = data
                if getattr(result, "error", None):
                    event_data["error"] = result.error
                if skipped:
                    event_data["skipped"] = True
                    event_data["reason"] = reason
                if metadata.get("duration_seconds") is not None:
                    event_data["duration_seconds"] = metadata["duration_seconds"]
                if metadata.get("degraded"):
                    event_data["degraded"] = True
                event_queue.put_nowait(json.dumps(event_data) + "\n")

            def on_node_skip(node_id: str):
                for node in task_graph.nodes:
                    if node.id == node_id:
                        node.status = TaskStatus.SKIPPED
                event_queue.put_nowait(
                    json.dumps(
                        {
                            "event": "node_skipped",
                            "node_id": node_id,
                            "duration_seconds": 0,
                            "timestamp": datetime.now().isoformat(),
                        }
                    )
                    + "\n"
                )

            executor_task = asyncio.create_task(
                executor.execute(
                    on_node_start=on_node_start,
                    on_node_complete=on_node_complete,
                    on_node_skip=on_node_skip,
                )
            )

            def record_terminal(task):
                record = _workflows.get(workflow_id)
                if record is not None and record.get("executor") is executor:
                    if task.cancelled():
                        record["status"] = "cancelled"
                    elif task.exception() is not None:
                        record["status"] = "failed"
                    else:
                        record["status"] = task.result()["status"]
                    record["updated_at"] = datetime.now().isoformat()

            executor_task.add_done_callback(record_terminal)

            try:
                async for event in _drain_event_queue(event_queue):
                    yield event

                while not executor_task.done():
                    async for event in _drain_event_queue(event_queue):
                        yield event
                    await asyncio.sleep(0.05)

                async for event in _drain_event_queue(event_queue):
                    yield event

                result = await executor_task

                def _mark_finished():
                    record = _workflows.get(workflow_id)
                    if record is not None:
                        record["status"] = result["status"]
                        record["updated_at"] = datetime.now().isoformat()

                async with _workflows_lock:
                    _mark_finished()
            finally:
                # 客户端断开（generator 关闭）时取消仍在运行的执行
                if not executor_task.done():
                    executor.cancel()
                    executor_task.cancel()

            yield (
                json.dumps(
                    {
                        "event": "workflow_completed",
                        "workflow_id": workflow_id,
                        "status": result["status"],
                        "summary": result["summary"],
                        "session_id": None,
                        "timestamp": datetime.now().isoformat(),
                    }
                )
                + "\n"
            )

            try:
                graph_dump = (
                    task_graph.model_dump()
                    if hasattr(task_graph, "model_dump")
                    else {
                        "workflow_id": task_graph.workflow_id,
                        "nodes": [
                            {"id": n.id, "type": n.type.value, "params": n.params, "depends_on": n.depends_on}
                            for n in task_graph.nodes
                        ],
                    }
                )
                history_record = WorkflowHistory(
                    workflow_id=workflow_id,
                    user_id=user_id,
                    request="直接执行工作流",
                    task_graph=graph_dump,
                    status=result["status"],
                    nodes_count=len(task_graph.nodes),
                    completed_nodes=result.get("summary", {}).get("completed_nodes", 0),
                    result_summary=json.dumps(result.get("summary", {}), ensure_ascii=False)[:1000],
                )
                db.add(history_record)
                await db.commit()
                logger.info(f"工作流直接执行历史记录已保存: {workflow_id}")
            except Exception as e:
                logger.error(f"保存工作流历史记录失败: {e}")

        except Exception as e:
            logger.error(f"直接执行工作流失败: {e}", exc_info=True)
            yield (
                json.dumps(
                    {
                        "event": "workflow_error",
                        "error": "execution_failed",
                        "message": "工作流执行失败，请稍后重试",
                        "timestamp": datetime.now().isoformat(),
                    }
                )
                + "\n"
            )

    return StreamingResponse(
        generate_events(),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


@router.get("/export/{workflow_id}")
async def export_workflow(
    workflow_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    """
    导出工作流 JSON

    Args:
        workflow_id: 工作流 ID
    """
    user_id = token.get("sub") or token.get("user_id")

    async with _workflows_lock:
        workflow_data = _workflows.get(workflow_id)
        if workflow_data is not None:
            if str(workflow_data.get("user_id")) != str(user_id):
                raise HTTPException(status_code=403, detail="无权导出此工作流")
            task_graph = workflow_data["task_graph"]

            if hasattr(task_graph, "model_dump"):
                export_data = task_graph.model_dump()
            else:
                export_data = {
                    "workflow_id": task_graph.workflow_id,
                    "version": task_graph.version,
                    "nodes": [
                        {
                            "id": node.id,
                            "type": node.type.value,
                            "params": node.params,
                            "depends_on": node.depends_on,
                        }
                        for node in task_graph.nodes
                    ],
                    "timeout": task_graph.timeout,
                    "exportable": task_graph.exportable,
                }

            return {
                "workflow_id": workflow_id,
                "export_data": export_data,
            }

    # 进程重启或缓存过期后，内存中已没有运行态，但历史记录仍在数据库。
    if not hasattr(db, "execute"):
        # 直接调用（未经 FastAPI 依赖注入）时没有可用会话，保持原有 404 语义。
        raise HTTPException(status_code=404, detail="Workflow not found")
    result = await db.execute(
        select(WorkflowHistory)
        .where(WorkflowHistory.workflow_id == workflow_id)
        .where(WorkflowHistory.user_id == str(user_id))
    )
    record = result.scalars().first()
    graph = record.task_graph if record is not None else None
    if not graph:
        raise HTTPException(status_code=404, detail="Workflow not found")

    return {
        "workflow_id": workflow_id,
        "export_data": {
            "workflow_id": graph.get("workflow_id") or workflow_id,
            "version": graph.get("version") or "1.0",
            "nodes": graph.get("nodes") or [],
            "timeout": graph.get("timeout") or 1800,
            "exportable": graph.get("exportable", True),
        },
    }


@router.delete("/{workflow_id}")
async def delete_workflow(
    workflow_id: str,
    token: dict = Depends(verify_token),
):
    """
    删除工作流

    Args:
        workflow_id: 工作流 ID
    """
    user_id = token.get("sub") or token.get("user_id")

    async with _workflows_lock:
        if workflow_id not in _workflows:
            raise HTTPException(status_code=404, detail="Workflow not found")

        if _workflows[workflow_id].get("user_id") != user_id:
            raise HTTPException(status_code=403, detail="无权删除此工作流")

        del _workflows[workflow_id]

    return {
        "workflow_id": workflow_id,
        "status": "deleted",
        "message": "工作流已删除",
    }


@router.get("/history")
async def get_workflow_history(
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
    page: int = Query(1, ge=1, description="页码"),
    page_size: int = Query(20, ge=1, le=100, description="每页数量"),
):
    """获取当前用户的工作流历史记录"""
    user_id = token.get("sub") or token.get("user_id")

    query = (
        select(WorkflowHistory).where(WorkflowHistory.user_id == user_id).order_by(WorkflowHistory.created_at.desc())
    )

    from sqlalchemy import func

    total_result = await db.execute(select(func.count()).where(WorkflowHistory.user_id == user_id))
    total = total_result.scalar() or 0

    offset = (page - 1) * page_size
    result = await db.execute(query.offset(offset).limit(page_size))
    records = result.scalars().all()

    items = []
    for record in records:
        item = record.to_dict()
        if "status" in item:
            item["status"] = _effective_history_status(
                item.get("status"),
                item.get("result_summary"),
            )
        items.append(item)

    return {
        "total": total,
        "page": page,
        "page_size": page_size,
        "items": items,
    }


@router.get("/history/{workflow_id}")
async def get_workflow_history_detail(
    workflow_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    """获取工作流历史详情"""
    user_id = token.get("sub") or token.get("user_id")

    result = await db.execute(
        select(WorkflowHistory)
        .where(WorkflowHistory.workflow_id == workflow_id)
        .where(WorkflowHistory.user_id == user_id)
    )
    record = result.scalar_one_or_none()

    if not record:
        raise HTTPException(status_code=404, detail="工作流历史记录不存在")

    item = record.to_dict()
    if "status" in item:
        item["status"] = _effective_history_status(
            item.get("status"),
            item.get("result_summary"),
        )
    return item


@router.delete("/history/{workflow_id}")
async def delete_workflow_history(
    workflow_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    """删除工作流历史记录"""
    user_id = token.get("sub") or token.get("user_id")

    result = await db.execute(
        select(WorkflowHistory)
        .where(WorkflowHistory.workflow_id == workflow_id)
        .where(WorkflowHistory.user_id == user_id)
    )
    record = result.scalar_one_or_none()

    if not record:
        raise HTTPException(status_code=404, detail="工作流历史记录不存在")

    await db.delete(record)
    await db.commit()

    return {
        "workflow_id": workflow_id,
        "status": "deleted",
        "message": "工作流历史记录已删除",
    }
