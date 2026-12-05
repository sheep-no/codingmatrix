import asyncio
import json
import logging
import os
import re
import shutil
import time
from collections import deque
from collections.abc import AsyncIterator
from datetime import datetime, timezone
from difflib import SequenceMatcher
from pathlib import Path
from typing import Any

from fastapi import APIRouter, Body, Depends, HTTPException, Query, Request
from fastapi.responses import StreamingResponse
from sqlalchemy import and_, func, select
from sqlalchemy import delete as sql_delete
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from app.agent import OrchestratorAgent
from app.agent.models import DEFAULT_FAST_MODEL
from app.agent.orchestration import (
    IncrementalAdapter,
    SpecFirstAdapter,
    TraditionalAdapter,
    execute_core_generation,
    select_engine,
)
from app.agent.workflow_registry import (
    build_legacy_workflow,
    get_legacy_result,
    run_workflow,
)
from app.db.database import get_db
from app.db.models import ProjectSession
from app.services.generation_runtime import generation_runtime
from app.utils.security import verify_token

# SSE 透传事件类型集合：直接发送给前端（不被包装成 progress）
# 修复 v5.x → v6.x：test/validation/cost/perf/warning/file_rejected/step_detail
# 之前被错误包装成 progress 导致前端对应 UI 永远收不到数据
PASSTHROUGH_SSE_EVENTS: frozenset[str] = frozenset({
    # 进度类
    "thinking", "model_info", "file", "file_diff",
    # 实时统计/结果
    "test_results", "validation_results",
    "cost_update", "performance_metrics",
    # 警告/拒绝/步骤
    "warning", "file_rejected", "step_detail",
    # ReAct 反思事件
    "react_tool_call", "react_tool_result", "react_generating",
    "pipeline_mode",
})

# 客户端断开后允许后台继续生成的宽限期；超时仍无连接则停止，避免任务永久挂起。
BACKGROUND_DISCONNECT_GRACE_SECONDS = float(
    os.getenv("AGENT_BACKGROUND_GRACE_SECONDS", "1800")
)


def _pipeline_mode_payload(request, skill_context: str = "", *, incremental: bool | None = None) -> dict[str, Any]:
    """Describe engine, tool, and Skill routing for the model and the UI."""
    requested_engine = getattr(request, "engine", None)
    if incremental is None:
        incremental = bool(getattr(request, "incremental", False))
    # Same source as the execution path, so the banner never claims an engine
    # other than the one the workflow will actually run.
    engine = select_engine(requested_engine)
    frozen_tools = incremental and engine == "core"
    enable_skills = bool(getattr(request, "enable_skills", True))
    skills_injected = bool(skill_context)
    if not enable_skills:
        skills_label = "关闭"
    elif skills_injected:
        skills_label = "已注入"
    else:
        skills_label = "未匹配"
    tools = "frozen" if frozen_tools else "explore"
    message = (
        f"引擎 {engine} · {'增量' if incremental else '新建'} · "
        f"工具 {'冻结后直写' if frozen_tools else '可探盘'} · "
        f"Skill {skills_label}"
    )
    return {
        "type": "pipeline_mode",
        "engine": engine,
        "requested_engine": requested_engine,
        "incremental": incremental,
        "spec_first": bool(getattr(request, "spec_first", True)),
        "enable_skills": enable_skills,
        "skills_injected": skills_injected,
        "tools": tools,
        "frozen_contract": frozen_tools,
        "message": message,
        "timestamp": int(time.time() * 1000),
    }


def _pipeline_mode_banner(payload: dict[str, Any]) -> str:
    return (
        "[Pipeline Mode]\n"
        f"engine={payload['engine']} incremental={str(payload['incremental']).lower()} "
        f"tools={payload['tools']} skills_injected={str(payload['skills_injected']).lower()}\n"
        "If tools=frozen, do not call list_files or read_file; edit only contracted files.\n"
        "If tools=explore, inspect existing files before writing.\n\n"
    )


def _select_core_adapter(orchestrator, *, incremental: bool, spec_first: bool):
    if incremental:
        return IncrementalAdapter(orchestrator), "incremental"
    if spec_first:
        return SpecFirstAdapter(orchestrator), "spec_first"
    return TraditionalAdapter(orchestrator), "traditional"


def _core_request_metadata(request) -> dict[str, Any]:
    metadata = request.model_dump(
        include={
            "contracts", "framework", "runtime", "required_validation_scopes",
            "allowed_files", "change_plan",
        },
        exclude_none=True,
    )
    metadata["requested_paths"] = list(request.allowed_files)
    metadata["user_requirement"] = request.requirement
    return metadata


def _bind_local_validation_session(request: Any, conversation_id: str, user_id: str) -> str:
    """Map a stable workflow session to the Host session that runs its actions.

    Workflow state keeps the stable conversation id so checkpoints survive a
    Host re-handshake; only action delivery and result routing use the Host id.
    """
    host_session_id = getattr(request, "host_session_id", None)
    if not host_session_id:
        return conversation_id
    from app.api.v1.agent_host import bind_workflow_session

    try:
        bind_workflow_session(conversation_id, host_session_id, str(user_id))
    except (KeyError, PermissionError):
        raise HTTPException(status_code=403, detail="无权使用该 Agent Host 会话")
    return conversation_id


def _legacy_requirement_with_allowed_files(
    requirement: str,
    allowed_files: list[str],
) -> str:
    """Project the structured file boundary onto the legacy text contract."""
    if not allowed_files:
        return requirement
    frozen_paths = ", ".join(allowed_files)
    return (
        f"{requirement.rstrip()}\n\n"
        f"Generate exactly these files and no others: {frozen_paths}"
    )


def resolve_sync_output_dir(
    project_path: str | None,
    output_dir: str | None,
    user_id: str,
    timestamp: str,
) -> str:
    """同步 /orchestrate 端点的 output_dir 解析

    优先级：project_path > request.output_dir > 时间戳目录
    """
    return (
        project_path
        or output_dir
        or f"./projects/orchestrator/{timestamp}_{user_id}"
    )


def resolve_stream_output_dir(
    project_path: str | None,
    session_id: str | None,
    project_name: str | None,
    user_id: str,
    timestamp: str,
) -> tuple[str, str, str]:
    """流式 /orchestrate/stream 端点的 (output_dir, project_name, session_id) 解析

    优先级：
      1. project_path（增量模式：前端明确指定） → 取 Path 最后一段当 project_name
      2. session_id（续传） → 从 session_id 推导 project_name
      3. 全 new → 用 project_name 或时间戳

    Returns:
        (output_dir, project_name, session_id)
    """
    from app.api.v1.ai_agent.project_config import PROJECTS_BASE_DIR

    if project_path:
        resolved_name = Path(project_path).name
        resolved_session = (
            session_id
            if session_id
            else f"{user_id}_{resolved_name}"
        )
        # 归一化为相对于 PROJECTS_BASE_DIR 的路径：兼容历史请求中的
        # "./projects/" 前缀与 BASE 为绝对路径后的自身前缀
        output_dir = project_path
        for prefix in ("./projects/", f"{PROJECTS_BASE_DIR}/"):
            if output_dir.startswith(prefix):
                output_dir = output_dir[len(prefix):]
                break
        return output_dir, resolved_name, resolved_session

    if session_id:
        resolved_name = (
            session_id.replace(f"{user_id}_", "", 1)
            if session_id.startswith(f"{user_id}_")
            else session_id
        )
        output_dir = f"{user_id}/{resolved_name}"
        return output_dir, resolved_name, session_id

    resolved_name = project_name or f"untitled_{timestamp}"
    resolved_session = f"{user_id}_{resolved_name}"
    output_dir = f"{user_id}/{resolved_name}"
    return output_dir, resolved_name, resolved_session


def _generation_result_error(result: dict[str, Any]) -> str | None:
    """Return an actionable error when an orchestrator result is unsuccessful."""
    if result.get("success") is True:
        return None
    if result.get("validation_pending"):
        return "项目生成完成，静态校验通过；运行时测试未执行"
    if result.get("error_message"):
        return str(result["error_message"])
    errors = result.get("errors") or []
    if isinstance(errors, str):
        errors = [errors]
    if errors:
        return "；".join(
            str(error.get("message") or error)
            if isinstance(error, dict)
            else str(error)
            for error in errors
        )
    return "生成流程未达到成功终态"


from app.agent.conversation_store import get_conversation_store
from app.api.v1.AiProjectCode import (
    create_agent_session,
    log_tool_execution,
    record_agent_token_usage,
    update_model_stats,
)
from app.core.paths import PROJECTS_BASE_DIR
from app.utils.guardrails import check_disk_space, check_rate_limit

from .helpers import (
    _approval_queues,
    _create_project_session,
    _detect_and_clean_zombie_sessions,
    _validate_project_path,
    _validate_project_target,
    analyze_files_to_regenerate,
    cleanup_session_files,
    detect_resume_intent,
    get_feedback_learner,
    get_session_manager,
    get_spec_cache,
    get_user_recent_session,
    resolve_resume_session,
    verify_admin_token,
    verify_session_ownership,
)
from .schemas import (
    ComplexityAnalysisRequest,
    ComplexityAnalysisResponse,
    EvaluateRequest,
    EvaluateResponse,
    ModifyRequest,
    OrchestratorRequest,
    OrchestratorResponse,
    SearchSessionsRequest,
    SearchSessionsResponse,
    SessionMatch,
    TokenUsageStatsResponse,
)
from .single_file_generation import generate_single_file

_decision_queues: dict[str, asyncio.Queue] = {}
_cancel_events: dict[str, asyncio.Event] = {}
_pending_stream_owners: dict[str, str] = {}


def _generation_http_exception(error: Exception) -> HTTPException:
    """Expose actionable provider configuration failures to API clients."""
    message = str(error)
    if "Provider " in message and "not configured" in message:
        return HTTPException(status_code=503, detail=message)
    # 其余异常可能夹带路径、命令输出等内部信息，只回显通用文案。
    logger.exception("项目生成失败")
    return HTTPException(status_code=500, detail="项目生成失败，请稍后重试")
# 运行中的生成任务，用于浏览器重连
_active_tasks: dict[str, dict] = {}
_user_creation_locks: dict[str, asyncio.Lock] = {}


class _SseBroadcast:
    """Per-subscriber SSE fan-out with replay.

    A single asyncio.Queue shared by every (re)connecting client lets
    concurrent readers steal each other's events and drops whatever was
    consumed before a reconnect. Each subscriber owns a queue and receives a
    replay of the retained history, so a reconnect rebuilds full state without
    racing another subscriber.
    """

    def __init__(self, history_limit: int = 5000):
        self._history: deque = deque(maxlen=history_limit)
        self._subscribers: set = set()

    def publish(self, item: str) -> None:
        self._history.append(item)
        for subscriber in list(self._subscribers):
            subscriber.put_nowait(item)

    def subscribe(self) -> asyncio.Queue:
        subscriber: asyncio.Queue = asyncio.Queue()
        for item in self._history:
            subscriber.put_nowait(item)
        self._subscribers.add(subscriber)
        return subscriber

    def unsubscribe(self, subscriber: asyncio.Queue) -> None:
        self._subscribers.discard(subscriber)

    def has_subscribers(self) -> bool:
        return bool(self._subscribers)


def _register_pending_stream(session_id: str, user_id: str) -> asyncio.Event:
    """Allow cancel before the session row exists in DB."""
    existing_owner = _pending_stream_owners.get(session_id)
    if existing_owner is not None and existing_owner != str(user_id):
        # 不得用他人正在运行的 session_id 覆盖 owner，否则后续可越权取消/审批他人会话
        raise HTTPException(status_code=404, detail="会话不存在或无访问权限")
    _pending_stream_owners[session_id] = str(user_id)
    event = _cancel_events.get(session_id)
    if event is None:
        event = asyncio.Event()
        _cancel_events[session_id] = event
    generation_runtime.register_cancel_event(session_id, event)
    return event


def _signal_session_cancel(session_id: str) -> None:
    """Cancel in this worker and publish the signal to the other workers."""
    event = _cancel_events.get(session_id)
    if event is not None:
        event.set()
    generation_runtime.request_cancel(session_id)


def _register_concurrent_session(manager, role: str, session_id: str) -> None:
    register_for = getattr(manager, "register_session_for", None)
    if register_for is not None:
        register_for(role, session_id)
    else:
        manager.register_session(role)


def _unregister_concurrent_session(manager, role: str, session_id: str) -> None:
    unregister_for = getattr(manager, "unregister_session_for", None)
    if unregister_for is not None:
        unregister_for(role, session_id)
    else:
        manager.unregister_session(role)


def _cancelled_stream_response() -> StreamingResponse:
    async def cancelled_events():
        yield (
            f"data: {json.dumps({'type': 'cancelled', 'data': {'message': '项目已停止'}}, ensure_ascii=False)}\n\n"
        )

    return StreamingResponse(
        cancelled_events(),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


async def _client_disconnected(http_request: Request | None) -> bool:
    if http_request is None:
        return False
    try:
        return await http_request.is_disconnected()
    except Exception:
        return True


async def _iter_queue_events(
    queue: asyncio.Queue,
    gen_task: asyncio.Task,
    heartbeat_task: asyncio.Task,
    *,
    timeout: float = 60.0,
) -> AsyncIterator[str]:
    """Forward queued SSE frames until [DONE] or the generation task ends.

    Cancelling the heartbeat in a ``finally`` matters: when the client
    disconnects the ASGI server cancels this generator, so cleanup code placed
    after the loop would be skipped and the heartbeat task would keep
    publishing into a queue nobody reads.
    """
    try:
        while True:
            try:
                item = await asyncio.wait_for(queue.get(), timeout=timeout)
            except asyncio.TimeoutError:
                if gen_task.done():
                    break
                continue
            if item == "[DONE]":
                break
            yield item
    finally:
        heartbeat_task.cancel()


async def _mark_disconnected_if_stale(active_task: dict) -> bool:
    """Return True when no live SSE subscriber remains."""
    gen_task = active_task.get("gen_task")
    if gen_task is not None and gen_task.done():
        active_task["connected"] = False
        return True
    if await _client_disconnected(active_task.get("http_request")):
        active_task["connected"] = False
        return True
    return not active_task.get("connected", True)


async def _supersede_running_generation(
    db: AsyncSession,
    session: ProjectSession,
    reason: str = "客户端断开后被新任务取代",
) -> None:
    session_id = session.session_id
    _signal_session_cancel(session_id)
    await _cancel_active_generation(session_id)
    sm = await get_session_manager()
    try:
        await sm.cancel_session(session_id)
        async with sm._lock:
            sm._active_sessions.pop(session_id, None)
    except Exception:
        logger.warning("取代旧任务时 SessionManager 清理失败 | session=%s", session_id)
    session.status = "cancelled"
    session.lifecycle_status = "archived"
    session.error_message = reason
    await db.commit()
    await _cleanup_session_queues(session_id)


async def _cancel_active_generation(session_id: str) -> bool:
    """Cancel an in-process generation task and wait for its cleanup."""
    active_task = _active_tasks.pop(session_id, None)
    if not active_task:
        return False
    _cancel_background_abandon(active_task)
    gen_task = active_task.get("gen_task")
    if not gen_task or gen_task.done():
        return True
    gen_task.cancel()
    try:
        await asyncio.wait_for(gen_task, timeout=5.0)
    except asyncio.CancelledError:
        pass
    except asyncio.TimeoutError:
        logger.warning("生成任务取消等待超时 | session=%s", session_id)
    return True

logger = logging.getLogger(__name__)


async def _cancel_stream_generation(
    session_id: str,
    cancel_event: asyncio.Event,
    generation_task: asyncio.Task,
    *,
    grace_seconds: float = 1.0,
) -> None:
    """Propagate an SSE disconnect and reclaim the generation task."""
    cancel_event.set()
    if not generation_task.done():
        try:
            await asyncio.wait_for(
                asyncio.shield(generation_task),
                timeout=grace_seconds,
            )
        except asyncio.TimeoutError:
            generation_task.cancel()
    await asyncio.gather(generation_task, return_exceptions=True)
    active = _active_tasks.get(session_id)
    if active is not None and active.get("gen_task") is generation_task:
        _cancel_background_abandon(active)
        _active_tasks.pop(session_id, None)


async def _watch_stream_disconnect(
    http_request: Request,
    session_id: str,
    cancel_event: asyncio.Event,
    generation_task: asyncio.Task,
    *,
    channel: "_SseBroadcast | None" = None,
    subscriber_queue: asyncio.Queue | None = None,
) -> None:
    """Mark the SSE subscriber gone. Explicit cancel still stops generation."""
    try:
        while not cancel_event.is_set() and not generation_task.done():
            if await http_request.is_disconnected():
                logger.info("[SSE] 检测到客户端断开，生成转后台 | session=%s", session_id)
                if channel is not None and subscriber_queue is not None:
                    channel.unsubscribe(subscriber_queue)
                active = _active_tasks.get(session_id)
                if active:
                    active["connected"] = (
                        channel.has_subscribers() if channel is not None else False
                    )
                    if not active["connected"]:
                        _schedule_background_abandon(session_id, active)
                return
            await asyncio.sleep(0.25)
    except asyncio.CancelledError:
        return


def _cancel_background_abandon(active: dict) -> None:
    abandon_task = active.pop("abandon_task", None)
    if abandon_task is not None and not abandon_task.done():
        abandon_task.cancel()


def _schedule_background_abandon(session_id: str, active: dict) -> None:
    """Stop a detached generation after the reconnect grace period."""
    existing = active.get("abandon_task")
    if existing is not None and not existing.done():
        return
    gen_task = active.get("gen_task")
    if gen_task is None or gen_task.done():
        return
    active["abandon_task"] = asyncio.create_task(
        _abandon_background_generation(session_id, gen_task)
    )


async def _abandon_background_generation(
    session_id: str,
    gen_task: asyncio.Task,
) -> None:
    try:
        await asyncio.sleep(BACKGROUND_DISCONNECT_GRACE_SECONDS)
    except asyncio.CancelledError:
        return

    active = _active_tasks.get(session_id)
    if active is None or active.get("gen_task") is not gen_task:
        return
    if active.get("connected") or gen_task.done():
        return

    logger.warning(
        "[SSE] 后台生成超过 %.0fs 无连接，停止任务 | session=%s",
        BACKGROUND_DISCONNECT_GRACE_SECONDS,
        session_id,
    )
    cancel_event = active.get("cancel_event")
    if cancel_event is not None:
        cancel_event.set()
    gen_task.cancel()
    try:
        await asyncio.wait_for(gen_task, timeout=5.0)
    except (asyncio.CancelledError, asyncio.TimeoutError):
        pass
    except Exception:
        logger.debug("后台任务停止时异常 | session=%s", session_id, exc_info=True)
    sm = await get_session_manager()
    await sm.cancel_session(session_id)


def _skill_context_for_user(user_id: str, requirement: str = "") -> str:
    """Build a bounded, namespaced Skill context for the Web Agent."""
    from app.agent.skill_catalog import discovery_terms
    from app.api.v1.agent_host import get_latest_session_skills
    from app.services.custom_skill_manager import get_skill_manager
    from app.services.skill_registry import get_registry

    sections = []

    def matches_skill(name: str, description: str = "") -> bool:
        query_terms = discovery_terms(requirement)
        skill_terms = {
            term
            for value in (name, description)
            for term in discovery_terms(value)
        }
        return len(query_terms & skill_terms) >= 2

    workspace_skills = get_registry().discover_skills(requirement)
    for skill in workspace_skills:
        sections.append(f"[{skill.name}]\n{skill.content}")
    manager = get_skill_manager()
    for skill in manager.list_skills(owner_user_id=str(user_id)):
        if not matches_skill(skill.get("name", ""), skill.get("description", "")):
            continue
        detail = manager.get_skill(skill["name"], owner_user_id=str(user_id))
        if detail:
            sections.append(f"[user:{skill['name']}]\n{detail['content']}")
    for name, skill in get_latest_session_skills(str(user_id)).items():
        content = skill.get("content") if isinstance(skill, dict) else None
        description = skill.get("description", "") if isinstance(skill, dict) else ""
        if isinstance(content, str) and matches_skill(name, description):
            sections.append(f"[{name}]\n{content}")
    if not sections:
        return ""
    logger.info(
        "Skill context assembled | user=%s | workspace_selected=%d | total=%d",
        user_id, len(workspace_skills), len(sections),
    )
    return "\n\n[Available Skills]\n" + "\n\n".join(sections)[:200_000]
router = APIRouter()

# 分析类意图关键词
_ANALYZE_KEYWORDS = [
    "分析", "改进", "优化", "建议", "review", "审查", "评估", "怎么样",
    "有什么", "哪些", "如何改进", "代码质量", "架构", "安全", "性能",
    "帮我看看", "帮我分析", "帮我review", "帮我评估",
    "analyze", "improve", "optimize", "suggest", "evaluate", "assess",
    "what do you think", "how to improve", "code review",
]


def _is_analyze_intent(requirement: str) -> bool:
    """判断用户意图是分析还是修改"""
    req_lower = requirement.lower()
    for keyword in _ANALYZE_KEYWORDS:
        if keyword in req_lower:
            return True
    return False


def _resolve_project_dir(project_path: str) -> tuple[Path | None, str | None]:
    """同步解析项目目录（供线程池调用，避免阻塞事件循环）。

    返回 (project_dir, error)：成功时 error 为 None；失败时 project_dir 为 None，
    error 为 "missing"（不存在）或 "not_dir"（不是目录）。
    """
    if Path(project_path).is_absolute():
        project_dir = Path(project_path).resolve()
    else:
        # 支持两种相对路径格式：
        # 1. "projects/1/untitled_xxx" - 相对于工作区根目录
        # 2. "1/untitled_xxx" - 相对于 projects 目录
        workspace_dir = Path(".").resolve()
        projects_dir = workspace_dir / "projects"
        candidate = (workspace_dir / project_path).resolve()
        if candidate.exists() and candidate.is_dir():
            project_dir = candidate
        else:
            project_dir = (projects_dir / project_path).resolve()

    if not project_dir.exists():
        return None, "missing"
    if not project_dir.is_dir():
        return None, "not_dir"
    return project_dir, None


def _locate_snapshot_project_dir(session_id: str, output_dir: str | None = None) -> Path | None:
    """同步定位快照所属项目目录（供线程池调用）。

    会话表保存的 output_dir 才是生成物的真实位置（绝对路径或相对于
    PROJECTS_BASE_DIR 的路径）；仅在缺少记录时回退到历史上的两个固定目录。
    全部候选都不存在时返回 None。
    """
    if output_dir:
        project_dir, error = _resolve_project_dir(output_dir)
        if error is None:
            return project_dir

    candidates = (
        Path("orchestrator") / session_id,
        Path("user_uploads") / session_id,
    )
    for project_dir in candidates:
        if project_dir.exists():
            return project_dir
    return None


async def _cleanup_session_queues(session_id: str, expected_cancel_event: asyncio.Event | None = None):
    """清理会话相关的队列，防止内存泄漏。
    
    Args:
        session_id: 会话 ID
        expected_cancel_event: 如果提供，只在 cancel_event 仍是同一个对象时才删除（防止旧任务清理新任务的资源）
    """
    current_event = _cancel_events.get(session_id)
    owns_session = (
        expected_cancel_event is None
        or current_event is None
        or current_event is expected_cancel_event
    )
    if not owns_session:
        # 有更新的任务接管了该 session，不能清理属于它的资源。
        return
    # 队列也属于当前任务，必须在归属确认之后再删，否则旧任务会误删新任务的队列。
    if session_id in _approval_queues:
        del _approval_queues[session_id]
    _decision_queues.pop(session_id, None)
    if current_event is not None:
        del _cancel_events[session_id]
        generation_runtime.release_cancel_event(session_id, current_event)
    # cancel_event 可能已被其它路径清理，owner 仍需回收，避免字典无界增长。
    _pending_stream_owners.pop(session_id, None)


async def _cleanup_all_queues():
    """清理所有队列（用于异常恢复）"""
    for session_id, event in list(_cancel_events.items()):
        generation_runtime.release_cancel_event(session_id, event)
    _approval_queues.clear()
    _decision_queues.clear()
    _cancel_events.clear()
    _pending_stream_owners.clear()


async def _handle_analyze_request(request: ModifyRequest, project_dir: Path, user_id: str) -> dict:
    """处理分析类请求 — 只读代码，返回自然语言分析"""
    from app.agent.backend_engineer import BackendEngineer
    from app.agent.dynamic_model_router import get_dynamic_router

    # 获取模型配置
    dynamic_router = await get_dynamic_router()
    model_name = await dynamic_router.get_best_model(
        ["THUDM/GLM-Z1-9B-0414", "Qwen/Qwen3-8B"],
        task_type="analyze"
    )

    # 创建工程师实例
    engineer = BackendEngineer(
        role_name="代码分析师",
        model_name=model_name,
        task_type="generate",
    )

    # 读取项目上下文
    project_context = {}
    dep_graph_path = project_dir / ".dep_graph.json"
    if dep_graph_path.exists():
        try:
            from app.agent.dependency_graph import DependencyGraph
            dep_graph = DependencyGraph.load(str(dep_graph_path))
            # 尝试从节点推断语言
            language = "python"  # 默认
            for node in dep_graph.nodes.values():
                if hasattr(node, 'file_type') and node.file_type == "frontend":
                    language = "javascript"
                    break
            project_context["architecture"] = {
                "language": language,
            }
        except Exception:
            pass

    # 调用分析模式
    try:
        logger.info(f"开始分析: {request.requirement[:50]}...")
        result = await engineer.analyze(
            question=request.requirement,
            project_path=str(project_dir),
            project_context=project_context,
        )
        logger.info(f"分析完成: {type(result)}, 长度: {len(result) if result else 0}")
        
        # 确保 result 是字符串
        if not isinstance(result, str):
            result = str(result)
        
        return {
            "code": 0,
            "type": "analysis",
            "data": {
                "analysis": result,
                "project_path": str(project_dir),
            }
        }
    except Exception as e:
        logger.exception(f"分析失败: {e}")
        raise HTTPException(status_code=500, detail="分析失败") from e


@router.post("/modify")
async def modify_project(
    request: ModifyRequest,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    user_id = token.get("sub", "anonymous")
    if not user_id or user_id == "anonymous" or not user_id.isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")
    # 防护：检查速率限制
    rate_ok, rate_msg, retry_after = check_rate_limit(f"modify:{user_id}")
    if not rate_ok:
        raise HTTPException(
            status_code=429,
            detail=rate_msg,
            headers={"Retry-After": str(retry_after)},
        )

    # 防护：检查磁盘空间
    disk_ok, disk_msg = check_disk_space(PROJECTS_BASE_DIR)
    if not disk_ok:
        raise HTTPException(status_code=507, detail=disk_msg)

    # 支持 project_path 或 output_dir
    project_path = request.project_path or request.output_dir
    if not project_path:
        raise HTTPException(status_code=400, detail="需要提供 project_path 或 output_dir")

    # 解析并校验项目目录（范围 + 归属 + 存在性，文件系统操作放到工作线程）
    project_dir = await asyncio.to_thread(
        _validate_project_path, project_path, user_id
    )

    # 意图判断：分析类请求走 analyze 逻辑
    if request.requirement and _is_analyze_intent(request.requirement):
        logger.info(f"检测到分析类意图: {request.requirement[:50]}...")
        return await _handle_analyze_request(request, project_dir, user_id)

    session_id = request.session_id or f"modify_{user_id}_{datetime.now().strftime('%Y%m%d_%H%M%S')}"

    # 多轮会话：读取历史并拼接到 requirement
    conversation_store = get_conversation_store()
    history = await conversation_store.get_history_async(session_id, user_id)
    if history:
        # 截断历史（保留最近 10 轮，最多 4000 token）
        history = conversation_store.truncate_history(history)
        # 构建上下文
        history_text = "\n".join(
            f"{m['role']}: {m['content'][:300]}" for m in history
        )
        enhanced_requirement = f"[历史对话]\n{history_text}\n\n[当前需求]\n{request.requirement}"
        logger.info(f"多轮会话: 加载 {len(history)} 条历史消息")
    else:
        enhanced_requirement = request.requirement

    # 保存用户消息到历史（先写数据库，再写 Redis）
    await conversation_store.append_message(session_id, user_id, "user", request.requirement)
    pipeline_mode = _pipeline_mode_payload(request, incremental=True)
    enhanced_requirement = _pipeline_mode_banner(pipeline_mode) + enhanced_requirement

    sm = await get_session_manager()
    cache = await get_spec_cache()
    learner = await get_feedback_learner()

    # 更新 DB session 状态
    result = await db.execute(
        select(ProjectSession).where(ProjectSession.session_id == session_id)
    )
    existing_session = result.scalar_one_or_none()
    if existing_session:
        existing_session.status = "running"
        existing_session.lifecycle_status = "active"
        existing_session.last_activity_at = datetime.now(timezone.utc)
        existing_session.requirement = request.requirement
        await db.commit()
    else:
        await _create_project_session(db, int(user_id), session_id, request.requirement, str(project_dir))

    queue: asyncio.Queue = asyncio.Queue()
    cancel_event = asyncio.Event()

    async def event_generator() -> AsyncIterator[str]:
        logger.info(f"[SSE] modify event_generator 开始 | session={session_id}")
        try:
            await queue.put(f"data: {json.dumps(pipeline_mode, ensure_ascii=False)}\n\n")
            async def stream_callback(msg: str):
                try:
                    progress_data = json.loads(msg)
                    msg_type = progress_data.get("type", "")
                    if msg_type in PASSTHROUGH_SSE_EVENTS:
                        await queue.put(f"data: {json.dumps(progress_data, ensure_ascii=False)}\n\n")
                    else:
                        await queue.put(f"data: {json.dumps({'type': 'progress', 'data': progress_data}, ensure_ascii=False)}\n\n")
                except json.JSONDecodeError:
                    await queue.put(f"data: {json.dumps({'type': 'log', 'data': {'message': msg}}, ensure_ascii=False)}\n\n")

            orchestrator = OrchestratorAgent(
                output_dir=str(project_dir),
                enable_review=request.enable_review,
                enable_validation=request.enable_validation,
                enable_error_recovery=request.enable_error_recovery,
                memory_enabled=request.enable_memory,
                spec_first=True,
                dependency_graph=True,
                cross_validation_fallback=request.cross_validation_fallback,
                callback=stream_callback,
                session_manager=sm,
                session_id=session_id,
                incremental=True,
                spec_cache=cache,
                feedback_learner=learner,
                api_key_token=request.api_key_token,
                cancel_event=cancel_event,
            )

            async def run_generation():
                try:
                    logger.info(f"[SSE] 开始增量修改 | session={session_id}")
                    core_task_id = f"{session_id}-{time.time_ns()}"

                    async def run_incremental_core(state):
                        return await execute_core_generation(
                            IncrementalAdapter(orchestrator),
                            requirement=enhanced_requirement,
                            task_id=core_task_id,
                            session_id=session_id,
                            mode="incremental",
                            output_dir=project_dir,
                            metadata={"project_path": str(project_dir)},
                            cancel_event=cancel_event,
                        )

                    workflow = build_legacy_workflow(
                        "modify",
                        "/modify",
                        lambda _state: orchestrator.generate_incremental(
                            requirement=enhanced_requirement
                        ),
                        core_handler=run_incremental_core,
                    )
                    graph_state = await run_workflow(
                        workflow,
                        session_id=_bind_local_validation_session(request, session_id, user_id),
                        task_id=session_id,
                        metadata={
                            **({"engine": request.engine} if request.engine is not None else {}),
                            "project_path": str(project_dir),
                            "required_validation_scopes": request.required_validation_scopes,
                        },
                        db=db,
                        user_id=int(user_id),
                    )
                    gen_result = get_legacy_result(graph_state)
                    files_generated = gen_result.get("total_files_created", 0)
                    files_total = gen_result.get("total_files", 0)
                    await sm.complete_session(session_id, files_generated=files_generated, files_total=files_total)
                    await record_agent_token_usage(db, int(user_id), session_id, gen_result)
                    await queue.put(f"data: {json.dumps({'type': 'done', 'data': gen_result}, ensure_ascii=False)}\n\n")

                    # 保存助手回复到历史（先写数据库，再写 Redis）
                    summary = f"修改完成: 生成 {files_generated} 个文件"
                    if gen_result.get("errors"):
                        summary += f", {len(gen_result['errors'])} 个错误"
                    await conversation_store.append_message(session_id, user_id, "assistant", summary)

                    # 记录到 DB
                    execution_time = gen_result.get("elapsed_time", 0)
                    await log_tool_execution(
                        db, session_id, "orchestrator_modify",
                        {"requirement": request.requirement, "project_path": request.project_path},
                        json.dumps(gen_result, ensure_ascii=False)[:5000],
                        success=gen_result.get("success", False),
                        execution_time=execution_time
                    )
                except Exception as e:
                    logger.exception(f"[SSE] 增量修改失败: {e}")
                    await sm.complete_session(session_id, errors=[str(e)])
                    await queue.put(f"data: {json.dumps({'type': 'error', 'data': {'error': str(e)}}, ensure_ascii=False)}\n\n")
                finally:
                    await queue.put("[DONE]")

            gen_task = asyncio.create_task(run_generation())

            # 心跳
            async def heartbeat_sender():
                while not cancel_event.is_set():
                    await asyncio.sleep(5)
                    try:
                        await queue.put(": heartbeat\n\n")
                    except Exception:
                        break

            heartbeat_task = asyncio.create_task(heartbeat_sender())

            # SSE 流输出
            async for item in _iter_queue_events(queue, gen_task, heartbeat_task):
                yield item
            logger.info(f"[SSE] modify event_generator 结束 | session={session_id}")

        except Exception as e:
            logger.exception(f"[SSE] modify event_generator 异常: {e}")
            yield f"data: {json.dumps({'type': 'error', 'data': {'error': str(e)}}, ensure_ascii=False)}\n\n"

    return StreamingResponse(
        event_generator(),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no"
        }
    )


@router.post("/orchestrate", response_model=OrchestratorResponse)
async def orchestrate_project(
    request: OrchestratorRequest,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    user_id = token.get("sub", "anonymous")
    if not user_id or user_id == "anonymous" or not user_id.isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")

    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    # 优先级：前端传来的 project_path > request.output_dir > 时间戳目录
    output_dir = resolve_sync_output_dir(
        request.project_path, request.output_dir, user_id, timestamp
    )
    await asyncio.to_thread(_validate_project_target, output_dir, user_id)

    logger.info(f"Orchestrator 生成请求 | user={user_id} | requirement={request.requirement[:50]}...")

    session = await create_agent_session(
        db, int(user_id), "orchestrator", request.requirement
    )
    session_id = session.id if session else None
    from app.utils.aicloud.llm_caller import (
        begin_llm_call_metrics,
        finish_llm_call_metrics,
    )

    metrics_token = begin_llm_call_metrics()
    metrics_active = True

    def close_generation_metrics() -> dict[str, int]:
        nonlocal metrics_active
        if not metrics_active:
            return {}
        metrics_active = False
        return finish_llm_call_metrics(metrics_token)

    try:
        single_file_result = None if request.engine == "core" else await generate_single_file(
            requirement=request.requirement,
            project_name=request.project_name,
            api_key_token=request.api_key_token,
            provider_id=request.provider_id,
        )
    except Exception:
        close_generation_metrics()
        raise
    if single_file_result is not None:
        single_file_result["session_id"] = session_id
        single_file_result["generation_metrics"] = close_generation_metrics()
        return OrchestratorResponse(**single_file_result)

    skill_context = (
        _skill_context_for_user(user_id, request.requirement)
        if request.enable_skills
        else ""
    )
    pipeline_mode = _pipeline_mode_payload(request, skill_context)
    generation_requirement = (
        _pipeline_mode_banner(pipeline_mode) + request.requirement + skill_context
    )
    legacy_requirement = _legacy_requirement_with_allowed_files(
        generation_requirement,
        request.allowed_files,
    )

    start_time = time.time()

    try:
        orchestrator = OrchestratorAgent(
            output_dir=output_dir,
            enable_review=request.enable_review,
            enable_validation=request.enable_validation,
            enable_error_recovery=request.enable_error_recovery,
            memory_enabled=request.enable_memory,
            spec_first=request.spec_first,
            dependency_graph=request.dependency_graph,
            cross_validation_fallback=request.cross_validation_fallback,
            callback=lambda msg: logger.info(f"Orchestrator 进度: {msg[:200]}"),
            session_id=session_id,
            incremental=request.incremental,
            evaluation_only=request.evaluation_only,
            api_key_token=request.api_key_token,
            provider_id=request.provider_id,
        )
        
        core_task_id = f"{session_id or Path(output_dir).name}-{time.time_ns()}"

        async def run_orchestrate_core(state):
            adapter, mode = _select_core_adapter(
                orchestrator,
                incremental=request.incremental,
                spec_first=request.spec_first,
            )
            return await execute_core_generation(
                adapter,
                requirement=generation_requirement,
                task_id=core_task_id,
                session_id=str(session_id or output_dir),
                mode=mode,
                output_dir=orchestrator.output_dir,
                metadata=_core_request_metadata(request),
            )

        workflow = build_legacy_workflow(
            "orchestrate",
            "/orchestrate",
            lambda _state: orchestrator.generate(requirement=legacy_requirement),
            core_handler=run_orchestrate_core,
        )
        graph_state = await run_workflow(
            workflow,
            session_id=_bind_local_validation_session(
                request,
                str(session_id or output_dir),
                user_id,
            ),
            task_id=str(session_id or output_dir),
            metadata={
                **({"engine": request.engine} if request.engine is not None else {}),
                "requirement": request.requirement,
                "output_dir": output_dir,
                "required_validation_scopes": request.required_validation_scopes,
            },
            db=db,
            user_id=int(user_id),
        )
        result = get_legacy_result(graph_state)

        execution_time = time.time() - start_time
        await log_tool_execution(
            db, session_id, "orchestrator_generate",
            {"requirement": request.requirement, "output_dir": output_dir},
            json.dumps(result, ensure_ascii=False)[:5000] if result else None,
            success=result.get("success", False),
            execution_time=execution_time
        )

        for model in result.get("models_used", {}).values():
            await update_model_stats(
                db, int(user_id),
                model, model,
                success=result.get("success", False),
                execution_time=execution_time
            )

        result["generation_metrics"] = {
            **result.get("generation_metrics", {}),
            **close_generation_metrics(),
        }
        if session_id:
            await record_agent_token_usage(db, int(user_id), str(session_id), result)
        # Verification clients must inspect the same directory used by the agent.
        result["output_dir"] = str(
            await asyncio.to_thread(Path(orchestrator.output_dir).resolve)
        )
        return OrchestratorResponse(**result)

    except HTTPException:
        close_generation_metrics()
        raise
    except Exception as e:
        close_generation_metrics()
        logger.exception(f"Orchestrator 生成失败: {e}")
        raise _generation_http_exception(e) from e


# 客户端契约同时使用 /workflow/stream，复用同一流式实现。
@router.post("/workflow/stream", include_in_schema=False)
@router.post("/orchestrate/stream")
async def orchestrate_project_stream(
    request: OrchestratorRequest,
    http_request: Request,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    user_id = token.get("sub", "anonymous")

    if not user_id or user_id == "anonymous" or not user_id.isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")
    if request.project_path:
        await asyncio.to_thread(_validate_project_target, request.project_path, user_id)
    requested_session_id = request.session_id
    if requested_session_id:
        _register_pending_stream(requested_session_id, user_id)
        if _cancel_events[requested_session_id].is_set() or await _client_disconnected(http_request):
            return _cancelled_stream_response()
    if request.is_resume is True:
        if not request.session_id:
            raise HTTPException(status_code=422, detail="恢复必须指定 session_id")
        session = await verify_session_ownership(db, request.session_id, user_id)
        active = _active_tasks.get(session.session_id)
        if session.status != "running" or not active or active["gen_task"].done():
            raise HTTPException(status_code=409, detail="任务已结束或当前进程无可重连任务，请刷新详情")
        if not await _mark_disconnected_if_stale(active):
            raise HTTPException(status_code=409, detail="任务仍有订阅连接，请断开后重试")
        _cancel_background_abandon(active)
        active["connected"] = True

        async def resume_events():
            channel = active["channel"]
            subscriber_queue = channel.subscribe()
            try:
                while True:
                    try:
                        item = await asyncio.wait_for(subscriber_queue.get(), timeout=5)
                        if item == "[DONE]":
                            break
                        yield item
                    except asyncio.TimeoutError:
                        if active["gen_task"].done():
                            break
                        yield ": heartbeat\n\n"
            finally:
                channel.unsubscribe(subscriber_queue)
                active["connected"] = channel.has_subscribers()
                if not active["connected"]:
                    _schedule_background_abandon(session.session_id, active)

        return StreamingResponse(resume_events(), media_type="text/event-stream",
                                 headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"})
    skill_context = (
        _skill_context_for_user(user_id, request.requirement)
        if request.enable_skills
        else ""
    )
    pipeline_mode = _pipeline_mode_payload(request, skill_context)
    generation_requirement = (
        _pipeline_mode_banner(pipeline_mode) + request.requirement + skill_context
    )
    legacy_requirement = _legacy_requirement_with_allowed_files(
        generation_requirement,
        request.allowed_files,
    )

    # 防护：检查速率限制
    rate_ok, rate_msg, retry_after = check_rate_limit(f"stream:{user_id}")
    if not rate_ok:
        raise HTTPException(
            status_code=429,
            detail=rate_msg,
            headers={"Retry-After": str(retry_after)},
        )

    # 防护：检查磁盘空间
    disk_ok, disk_msg = check_disk_space(PROJECTS_BASE_DIR)
    if not disk_ok:
        raise HTTPException(status_code=507, detail=disk_msg)

    # 防护：检查 Prompt 注入
    from app.utils.guardrails import check_prompt_safety
    prompt_safe, prompt_msg = check_prompt_safety(request.requirement)
    if not prompt_safe:
        raise HTTPException(status_code=400, detail=prompt_msg)

    
    user_role = token.get("role", "user")
    
    # 每用户锁：防止并发请求的 TOCTOU 竞争
    lock = _user_creation_locks.setdefault(user_id, asyncio.Lock())
    
    async with generation_runtime.user_lock(user_id), lock:
        # 僵尸会话检测：清理 DB 中 status=running 但内存中无状态的会话
        await _detect_and_clean_zombie_sessions(db, user_id)
        
        # DB 并发检查：每用户最多一个 running 会话
        result = await db.execute(
            select(ProjectSession).where(
                ProjectSession.user_id == int(user_id),
                ProjectSession.status == "running"
            )
        )
        running_session = result.scalar_one_or_none()
        if running_session:
            # 检查是否有活跃的生成任务（浏览器重连场景）
            active_task = _active_tasks.get(running_session.session_id)
            incoming_session_id = request.session_id
            wants_new_session = (
                request.is_resume is not True
                and bool(incoming_session_id)
                and incoming_session_id != running_session.session_id
            )
            live_task = active_task and not active_task["gen_task"].done()
            if request.is_resume is None and live_task:
                stale = await _mark_disconnected_if_stale(active_task)
                if not stale:
                    raise HTTPException(status_code=409, detail="任务已有事件连接，请断开后重试")
                if wants_new_session:
                    logger.info(
                        "[SSE] 旧连接已断开，停止残留任务以启动新会话 | old=%s new=%s",
                        running_session.session_id,
                        incoming_session_id,
                    )
                    await _supersede_running_generation(db, running_session)
                else:
                    _cancel_background_abandon(active_task)
                    active_task["connected"] = True
                    logger.info(f"[SSE] 检测到活跃任务，允许重连 | session={running_session.session_id}")
                    async def reconnect_generator():
                        channel = active_task["channel"]
                        subscriber_queue = channel.subscribe()
                        try:
                            while True:
                                try:
                                    item = await asyncio.wait_for(subscriber_queue.get(), timeout=30.0)
                                    if item == "[DONE]":
                                        yield item
                                        break
                                    yield item
                                except asyncio.TimeoutError:
                                    if active_task["gen_task"].done():
                                        break
                                    continue
                        except asyncio.CancelledError:
                            logger.info(f"[SSE] 重连客户端断开 | session={running_session.session_id}")
                        finally:
                            channel.unsubscribe(subscriber_queue)
                            active_task["connected"] = channel.has_subscribers()
                            if not active_task["connected"]:
                                _schedule_background_abandon(
                                    running_session.session_id, active_task
                                )

                    return StreamingResponse(
                        reconnect_generator(),
                        media_type="text/event-stream",
                        headers={
                            "Cache-Control": "no-cache",
                            "Connection": "keep-alive",
                            "X-Accel-Buffering": "no"
                        }
                    )
            elif wants_new_session:
                logger.info(
                    "[SSE] 清理无活跃连接的残留 running 会话 | old=%s new=%s",
                    running_session.session_id,
                    incoming_session_id,
                )
                await _supersede_running_generation(db, running_session)
            else:
                raise HTTPException(
                    status_code=429,
                    detail={
                        "message": f"已有运行中的项目 '{running_session.session_id}'。请先完成或停止现有项目后再创建新项目。",
                        "session_id": running_session.session_id,
                        "created_at": running_session.created_at.isoformat() if running_session.created_at else None
                    }
                )

        # ========== 意图检测：处理"继续"语义 ==========
        resume_intent = await detect_resume_intent(
            request.requirement,
            api_key_token=request.api_key_token,
        ) if request.is_resume is None else {
            "is_resume": False, "has_changes": False, "additional_requirement": ""
        }
        is_resume = resume_intent.get("is_resume", False)
        has_changes = resume_intent.get("has_changes", False)
        additional_requirement = resume_intent.get("additional_requirement", "")
        
        if is_resume:
            # 方案 2：智能解析要恢复的 session
            target_session = await resolve_resume_session(
                db,
                user_id,
                request.requirement,
                api_key_token=request.api_key_token,
            )
            
            if target_session:
                # 恢复已有会话
                session_id = target_session.session_id
                output_dir = target_session.output_dir
                original_requirement = target_session.requirement
                
                # 智能匹配结果：检查是否匹配到最近 session
                recent_session = await get_user_recent_session(db, user_id, status_filter="running")
                used_recent = recent_session is not None and target_session.session_id == recent_session.session_id
                logger.info(f"继续会话 | session={session_id} | has_changes={has_changes} | matched_recent={used_recent}")
                
                # 如果有补充需求，合并需求
                if has_changes and additional_requirement:
                    merged_requirement = f"{original_requirement}\n\n补充需求：{additional_requirement}"
                    request.requirement = merged_requirement
                    
                    # 分析需要重新生成的文件
                    sm = await get_session_manager()
                    session_state = await sm.resume_session(session_id)
                    
                    if session_state and session_state.file_statuses:
                        generated_files = [f for f, s in session_state.file_statuses.items() if s.status == "completed"]
                        
                        if generated_files:
                            files_to_regenerate = await analyze_files_to_regenerate(
                                original_requirement,
                                additional_requirement,
                                generated_files,
                                api_key_token=request.api_key_token,
                            )
                            
                            # 删除需要重新生成的文件
                            for file_path in files_to_regenerate:
                                full_path = Path(output_dir) / file_path
                                if full_path.exists():
                                    full_path.unlink()
                                    logger.info(f"删除需要重新生成的文件: {file_path}")
                else:
                    # 纯继续，使用原始需求
                    request.requirement = original_requirement
            else:
                # 没有找到可恢复的会话，创建新会话
                logger.info("没有找到可恢复的会话，创建新会话")
                is_resume = False
        
        if not is_resume:
            # 优先级：前端传来的 project_path > session_id 推导 > 全新生成
            output_dir, _project_name, session_id = resolve_stream_output_dir(
                request.project_path,
                request.session_id,
                request.project_name,
                user_id,
                datetime.now().strftime("%Y%m%d_%H%M%S"),
            )
        # ========== 意图检测结束 ==========

        logger.info(f"Orchestrator 流式生成请求 | user={user_id} session={session_id}")

        if not is_resume:
            # Check if session already exists (e.g., incremental mode on completed session)
            result = await db.execute(
                select(ProjectSession).where(ProjectSession.session_id == session_id)
            )
            existing_session = result.scalar_one_or_none()
            if existing_session:
                # Update existing session for incremental generation
                existing_session.status = "running"
                existing_session.requirement = request.requirement
                existing_session.error_message = None
                try:
                    await db.commit()
                except IntegrityError as exc:
                    # 跨 worker 竞争：另一会话刚被置为 running，占用了每用户
                    # 唯一 running 名额（部分唯一索引兜底）
                    await db.rollback()
                    raise HTTPException(status_code=409, detail="该用户已有运行中的生成任务，请稍后再试") from exc
                logger.info(f"增量模式：更新已有会话 {session_id}")
            else:
                await _create_project_session(db, int(user_id), session_id, request.requirement, output_dir)
        else:
            # 继续时更新已有 session 状态为 running
            try:
                result = await db.execute(
                    select(ProjectSession).where(ProjectSession.session_id == session_id)
                )
                existing = result.scalar_one_or_none()
                if existing:
                    existing.status = "running"
                    existing.requirement = request.requirement
                    await db.commit()
                else:
                    await _create_project_session(db, int(user_id), session_id, request.requirement, output_dir)
            except HTTPException:
                raise
            except Exception:
                await db.rollback()
                await _create_project_session(db, int(user_id), session_id, request.requirement, output_dir)

    cancel_event = _register_pending_stream(session_id, user_id)
    if requested_session_id and requested_session_id != session_id:
        requested_cancel = _cancel_events.get(requested_session_id)
        if requested_cancel and requested_cancel.is_set():
            cancel_event.set()
    if cancel_event.is_set() or await _client_disconnected(http_request):
        cancel_event.set()
        try:
            result = await db.execute(
                select(ProjectSession).where(ProjectSession.session_id == session_id)
            )
            session_row = result.scalar_one_or_none()
            if session_row and session_row.status == "running":
                session_row.status = "cancelled"
                session_row.lifecycle_status = "archived"
                session_row.error_message = "用户取消"
                await db.commit()
        except Exception:
            logger.warning("取消启动前会话状态更新失败 | session=%s", session_id, exc_info=True)
        await db.close()
        await _cleanup_session_queues(session_id, cancel_event)
        return _cancelled_stream_response()

    # 注册并发计数
    from app.utils.dynamic_concurrent import ConcurrentLimitManager
    concurrent_mgr = ConcurrentLimitManager()
    _register_concurrent_session(concurrent_mgr, user_role, session_id)

    # 释放注入的 DB session，避免 SSE 长连接期间占用连接池
    await db.close()

    channel = _SseBroadcast()
    approval_queue: asyncio.Queue = asyncio.Queue()
    decision_queue: asyncio.Queue = asyncio.Queue()

    _approval_queues[session_id] = approval_queue
    _decision_queues[session_id] = decision_queue
    _cancel_events[session_id] = cancel_event

    async def approval_callback(file_path: str) -> bool:
        channel.publish(f"data: {json.dumps({'type': 'pause_for_approval', 'data': {'file_path': file_path, 'session_id': session_id}}, ensure_ascii=False)}\n\n")
        try:
            # 使用两个独立任务明确判断哪个先完成
            approval_task = asyncio.create_task(approval_queue.get())
            cancel_task = asyncio.create_task(cancel_event.wait())
            
            done, pending = await asyncio.wait(
                [approval_task, cancel_task],
                timeout=300,
                return_when=asyncio.FIRST_COMPLETED
            )
            
            # 取消未完成的任务
            for task in pending:
                task.cancel()
            
            # 检查是否因为取消而完成
            if cancel_event.is_set() or cancel_task in done:
                return False
            
            # 检查是否超时 - 超时视为拒绝，避免意外的 token 消耗
            if not done:
                logger.warning(f"审批超时: {file_path}，自动拒绝")
                return False
            
            # 获取审批结果
            result = approval_task.result()
            return result.get("approved", False) if isinstance(result, dict) else False
        except Exception as e:
            logger.error(f"审批回调异常: {file_path} - {e}")
            return False

    sm = await get_session_manager()
    cache = await get_spec_cache()
    learner = await get_feedback_learner()

    session_state = None
    if is_resume or request.incremental:
        session_state = await sm.resume_session(session_id)
    if session_state is None:
        await sm.create_session(
            requirement=request.requirement,
            output_dir=output_dir,
            session_id=session_id,
        )

    async def event_generator() -> AsyncIterator[str]:
        logger.info(f"[SSE] event_generator 开始 | session={session_id}")
        subscriber_queue = channel.subscribe()
        try:
            channel.publish(f"data: {json.dumps(pipeline_mode, ensure_ascii=False)}\n\n")
            async def decision_callback(questions):
                """等待用户决策的回调"""
                channel.publish(f"data: {json.dumps({'type': 'critical_decisions', 'data': {'session_id': session_id, 'decisions': questions}}, ensure_ascii=False)}\n\n")
                decision_task = asyncio.create_task(decision_queue.get())
                cancel_task = asyncio.create_task(cancel_event.wait())
                pending = set()
                try:
                    done, pending = await asyncio.wait(
                        [decision_task, cancel_task],
                        timeout=120,
                        return_when=asyncio.FIRST_COMPLETED
                    )
                    if cancel_event.is_set():
                        return None
                    for task in done:
                        result = task.result()
                        if result is not None:
                            return result
                    return None
                finally:
                    for task in pending:
                        task.cancel()

            async def stream_callback(msg: str):
                try:
                    progress_data = json.loads(msg)
                    # 决策已通过 decision_callback 处理，不再重复等待
                    msg_type = progress_data.get("type", "")
                    if msg_type in PASSTHROUGH_SSE_EVENTS:
                        channel.publish(f"data: {json.dumps(progress_data, ensure_ascii=False)}\n\n")
                    else:
                        channel.publish(f"data: {json.dumps({'type': 'progress', 'data': progress_data}, ensure_ascii=False)}\n\n")
                except json.JSONDecodeError:
                    channel.publish(f"data: {json.dumps({'type': 'log', 'data': {'message': msg}}, ensure_ascii=False)}\n\n")

            logger.info(f"[SSE] 创建 orchestrator | session={session_id}")
            orchestrator = OrchestratorAgent(
                output_dir=output_dir,
                enable_review=request.enable_review,
                enable_validation=request.enable_validation,
                enable_error_recovery=request.enable_error_recovery,
                memory_enabled=request.enable_memory,
                spec_first=request.spec_first,
                dependency_graph=request.dependency_graph,
                cross_validation_fallback=request.cross_validation_fallback,
                callback=stream_callback,
                session_manager=sm,
                session_id=session_id,
                incremental=request.incremental,
                spec_cache=cache,
                require_approval=request.require_approval,
                approval_callback=approval_callback if request.require_approval else None,
                feedback_learner=learner,
                evaluation_only=request.evaluation_only,
                api_key_token=request.api_key_token,
                provider_id=request.provider_id,
                cancel_event=cancel_event,
                decision_callback=decision_callback
            )

            async def run_generation():
                try:
                    if cancel_event.is_set():
                        logger.info(f"[SSE] 生成启动前已取消 | session={session_id}")
                        await sm.cancel_session(session_id)
                        channel.publish(f"data: {json.dumps({'type': 'cancelled', 'data': {'message': '项目已停止'}}, ensure_ascii=False)}\n\n")
                        return
                    logger.info(f"[SSE] 开始生成任务 | session={session_id}")
                    core_task_id = f"{session_id}-{time.time_ns()}"

                    async def run_stream_core(state):
                        adapter, mode = _select_core_adapter(
                            orchestrator,
                            incremental=request.incremental,
                            spec_first=request.spec_first,
                        )
                        return await execute_core_generation(
                            adapter,
                            requirement=generation_requirement,
                            task_id=core_task_id,
                            session_id=session_id,
                            mode=mode,
                            output_dir=orchestrator.output_dir,
                            metadata=_core_request_metadata(request),
                            cancel_event=cancel_event,
                        )

                    workflow = build_legacy_workflow(
                        "orchestrate_stream",
                        "/orchestrate/stream",
                        lambda _state: orchestrator.generate(
                            requirement=legacy_requirement
                        ),
                        core_handler=run_stream_core,
                    )
                    graph_state = await run_workflow(
                        workflow,
                        session_id=_bind_local_validation_session(request, session_id, user_id),
                        task_id=session_id,
                        metadata={
                            **({"engine": request.engine} if request.engine is not None else {}),
                            "requirement": request.requirement,
                            "output_dir": output_dir,
                            "provider_id": request.provider_id,
                            "required_validation_scopes": request.required_validation_scopes,
                            "allowed_files": request.allowed_files,
                        },
                        db=db,
                        user_id=int(user_id),
                    )
                    result = get_legacy_result(graph_state)
                    # 检查是否在生成完成后被取消（stop_project 竞态保护）
                    if cancel_event.is_set():
                        logger.info(f"[SSE] 生成完成后检测到取消信号，跳过 complete_session | session={session_id}")
                        await sm.cancel_session(session_id)
                        channel.publish(f"data: {json.dumps({'type': 'cancelled', 'data': {'message': '项目已停止'}}, ensure_ascii=False)}\n\n")
                        return
                    result_error = _generation_result_error(result)
                    if result_error:
                        # 文件已生成但静态/跨文件校验未通过：仍下发 done，
                        # 让前端保留文件列表并按 success=false 展示验证失败，
                        # 避免把产物丢掉或误显示成「项目生成完成」。
                        if not (
                            (result.get("validation_failed") or result.get("validation_pending"))
                            and result.get("files")
                        ):
                            logger.error("[SSE] 生成结果失败 | session=%s error=%s", session_id, result_error)
                            await sm.complete_session(session_id, errors=[result_error])
                            channel.publish(
                                f"data: {json.dumps({'type': 'error', 'data': {'error': result_error}}, ensure_ascii=False)}\n\n"
                            )
                            return
                        logger.warning(
                            "[SSE] 生成完成但验证未通过 | session=%s error=%s",
                            session_id,
                            result_error,
                        )
                        result = {
                            **result,
                            "success": False,
                            "error_message": result_error,
                        }
                        # 静态校验通过、仅运行时测试未执行时，文件已经产出；
                        # 会话应进入 completed，和 done 事件里的「已完成但待本地验证」
                        # 保持一致，避免 status=failed 而 error_message 像成功文案。
                        runtime_pending = bool(result.get("validation_pending"))
                        await sm.complete_session(
                            session_id,
                            errors=None if runtime_pending else [result_error],
                            files_generated=result.get("total_files_created", 0),
                            files_total=result.get("total_files", 0),
                        )
                        await record_agent_token_usage(db, int(user_id), session_id, result)
                        result = {**result, "project_path": output_dir, "session_id": session_id}
                        channel.publish(
                            f"data: {json.dumps({'type': 'done', 'data': result}, ensure_ascii=False)}\n\n"
                        )
                        return
                    files_generated = result.get("total_files_created", 0)
                    files_total = result.get("total_files", 0)
                    logger.info(f"[SSE] 生成完成 | session={session_id} files={files_generated}/{files_total}")
                    await sm.complete_session(session_id, files_generated=files_generated, files_total=files_total)
                    await record_agent_token_usage(db, int(user_id), session_id, result)
                    result = {**result, "project_path": output_dir, "session_id": session_id}
                    channel.publish(f"data: {json.dumps({'type': 'done', 'data': result}, ensure_ascii=False)}\n\n")
                except asyncio.CancelledError:
                    logger.info(f"[SSE] 生成任务被取消 | session={session_id}")
                    await sm.cancel_session(session_id)
                    raise
                except Exception as e:
                    logger.exception(f"[SSE] Orchestrator 流式生成失败: {e}")
                    await sm.complete_session(session_id, errors=[str(e)])
                    channel.publish(f"data: {json.dumps({'type': 'error', 'data': {'error': str(e)}}, ensure_ascii=False)}\n\n")
                finally:
                    await _cleanup_session_queues(session_id, cancel_event)
                    _unregister_concurrent_session(concurrent_mgr, user_role, session_id)
                    channel.publish("[DONE]")

            logger.info(f"[SSE] 创建生成任务 | session={session_id}")
            gen_task = asyncio.create_task(run_generation())

            # 存储活跃任务，支持浏览器重连
            _active_tasks[session_id] = {
                "gen_task": gen_task,
                "channel": channel,
                "cancel_event": cancel_event,
                "connected": True,
                "http_request": http_request,
            }

            # 心跳 task：每 5 秒发送一次心跳，防止浏览器/proxy 断连
            async def heartbeat_sender():
                while not cancel_event.is_set():
                    await asyncio.sleep(5)
                    try:
                        channel.publish("data: {\"type\": \"heartbeat\"}\n\n")
                    except Exception:
                        break

            heartbeat_task = asyncio.create_task(heartbeat_sender())
            disconnect_task = asyncio.create_task(
                _watch_stream_disconnect(
                    http_request,
                    session_id,
                    cancel_event,
                    gen_task,
                    channel=channel,
                    subscriber_queue=subscriber_queue,
                )
            )

            try:
                logger.info(f"[SSE] 开始等待队列消息 | session={session_id}")
                generation_completed = False
                while True:
                    try:
                        item = await asyncio.wait_for(subscriber_queue.get(), timeout=30.0)
                        logger.info(f"[SSE] 从队列获取消息 | session={session_id} type={item[:30] if len(item) > 30 else item}")
                        if item == "[DONE]":
                            generation_completed = True
                            break
                        yield item
                    except asyncio.TimeoutError:
                        # Check if generation task is still running
                        if gen_task.done():
                            logger.info(f"[SSE] 生成任务已完成 | session={session_id}")
                            generation_completed = True
                            break
                        continue
                logger.info(f"[SSE] 队列消息处理完成 | session={session_id}")
            except asyncio.CancelledError:
                logger.info(f"[SSE] 客户端断开连接，生成转入后台 | session={session_id}")
            finally:
                heartbeat_task.cancel()
                disconnect_task.cancel()
                channel.unsubscribe(subscriber_queue)
                active = _active_tasks.get(session_id)
                if active:
                    active["connected"] = channel.has_subscribers()
                    if active["connected"]:
                        _cancel_background_abandon(active)
                    elif not gen_task.done():
                        _schedule_background_abandon(session_id, active)
                # 不设置 cancel_event，不取消 gen_task
                # 生成任务在服务端独立运行，用户重新连接后可查看进度
                if not gen_task.done():
                    logger.info(f"[SSE] 生成任务仍在运行，转为后台模式 | session={session_id}")
                # 关键：判定"是否真正成功"必须看 gen_task 状态，而不是 generation_completed
                # generation_completed 可能在客户端断开的瞬间还没被置为 True
                # 但 gen_task 已完成且无异常 → 生成实际上已成功 → 不可标 cancelled
                gen_finished = gen_task.done()
                if generation_completed or gen_finished:
                    if active:
                        _cancel_background_abandon(active)
                    if cancel_event.is_set() or gen_task.cancelled():
                        logger.info(f"[SSE] 生成已停止 | session={session_id}")
                    else:
                        logger.info(f"[SSE] 生成已成功完成 | session={session_id}")
                    # 清理活跃任务
                    _active_tasks.pop(session_id, None)
                else:
                    logger.info(f"[SSE] 生成未完成，任务继续在后台运行 | session={session_id}")
                    # 注册完成回调，任务结束后清理 _active_tasks
                    def _on_task_done(t):
                        finished = _active_tasks.get(session_id)
                        if finished:
                            _cancel_background_abandon(finished)
                        _active_tasks.pop(session_id, None)
                        logger.info(f"[SSE] 后台任务完成，清理活跃任务 | session={session_id}")
                    gen_task.add_done_callback(_on_task_done)

        except asyncio.CancelledError:
            logger.info("[SSE] Orchestrator 流式响应被取消")
            await _cleanup_session_queues(session_id, cancel_event)
        except Exception as e:
            logger.error(f"[SSE] Orchestrator 流式生成器异常：{e}")
            await _cleanup_session_queues(session_id, cancel_event)
            yield f"data: {json.dumps({'type': 'error', 'data': {'error': str(e)}}, ensure_ascii=False)}\n\n"

    return StreamingResponse(
        event_generator(),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no"
        }
    )


# ==================== 停止项目 ====================


@router.post("/stop/{session_id}")
async def stop_project(
    session_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    """
    用户停止项目：取消运行中的生成任务 + 删除项目文件 + 释放资源
    
    用户已看到下载按钮和确认提示仍选择停止，说明已做好决定。
    后端应释放资源并删除文件，保护用户隐私。
    """
    user_id = token.get("sub", "anonymous")
    if not user_id or user_id == "anonymous" or not user_id.isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")
    
    # 查找会话
    result = await db.execute(
        select(ProjectSession).where(
            ProjectSession.session_id == session_id,
            ProjectSession.user_id == int(user_id)
        )
    )
    session = result.scalar_one_or_none()
    
    if not session:
        raise HTTPException(status_code=404, detail="会话不存在")
    
    if session.status != "running":
        raise HTTPException(status_code=400, detail=f"项目不在运行中，当前状态: {session.status}")
    
    # 1. 设置 cancel_event 通知生成任务停止
    _signal_session_cancel(session_id)

    from app.agent.workflow_registry import cancel_workflows_for_session
    await cancel_workflows_for_session(
        session_id,
        reason="用户停止",
        db=db,
        user_id=int(user_id),
    )
    
    # 2. 取消活跃任务并等待其 finally 清理资源
    await _cancel_active_generation(session_id)
    
    # 3. 删除项目文件（用户已确认停止，保护隐私）
    files_deleted = False
    if session.output_dir:
        files_deleted = cleanup_session_files(session.output_dir)
        logger.info(f"停止项目 - 清理文件: {session.output_dir} | 成功={files_deleted}")
    
    # 4. 更新 SessionManager 状态，释放内存
    sm = await get_session_manager()
    await sm.cancel_session(session_id)
    # 从内存中移除会话状态
    async with sm._lock:
        sm._active_sessions.pop(session_id, None)
    
    # 5. 更新 DB 状态
    session.status = "cancelled"
    session.lifecycle_status = "archived"
    session.error_message = "用户停止" if files_deleted else "用户停止（文件清理失败）"
    await db.commit()
    
    logger.info(f"用户停止项目 | user={user_id} session={session_id} files_deleted={files_deleted}")
    
    return {
        "message": "项目已停止，资源已释放",
        "session_id": session_id,
        "status": "cancelled",
        "files_deleted": files_deleted
    }


# ==================== 完成项目 ====================


@router.post("/complete/{session_id}")
async def complete_project(
    session_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    """
    用户表示项目完成：清理文件 + 更新状态为 completed
    
    Args:
        session_id: 会话 ID
        token: 用户 token
        db: 数据库会话
    """
    user_id = token.get("sub", "anonymous")
    if not user_id or user_id == "anonymous" or not user_id.isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")
    
    # 查找会话
    result = await db.execute(
        select(ProjectSession).where(
            ProjectSession.session_id == session_id,
            ProjectSession.user_id == int(user_id)
        )
    )
    session = result.scalar_one_or_none()
    
    if not session:
        raise HTTPException(status_code=404, detail="会话不存在")
    
    if session.status != "running":
        raise HTTPException(status_code=400, detail=f"项目不在运行中，当前状态: {session.status}")
    
    # 清理前先记录产物数量，避免用户点「完成」后统计被清成 0。
    from app.agent.session_manager import _count_project_files
    observed_files = _count_project_files(session.output_dir)

    # 清理文件
    if session.output_dir:
        cleanup_session_files(session.output_dir)
    
    # 更新状态
    session.status = "completed"
    session.lifecycle_status = "terminal"
    if observed_files > (session.files_generated or 0):
        session.files_generated = observed_files
    session.files_total = max(session.files_total or 0, session.files_generated or 0)
    session.completed_at = datetime.now(timezone.utc)
    await db.commit()
    
    logger.info(f"用户完成项目 | user={user_id} session={session_id}")
    
    return {
        "message": "项目已完成",
        "session_id": session_id,
        "status": "completed"
    }


# ==================== 方案 3：Agent 工具 - 搜索历史会话 ====================


def _parse_partial_scores(content: str, expected: int) -> list[float]:
    """从可能被截断的 JSON 中按顺序抢救分数。

    模型被 max_tokens 截断时，尾部的 JSON 括号会缺失；此时按位置取已经
    完整出现的数字，保证靠前的候选仍能参与排序。
    """
    import re

    match = re.search(r'"scores"\s*:\s*\[(.*)', content, re.DOTALL)
    if not match:
        return []
    numbers = re.findall(r'\d+(?:\.\d+)?', match.group(1))
    values = []
    for raw in numbers[:expected]:
        value = float(raw)
        if value > 1:
            break
        values.append(value)
    return values


def _parse_partial_score_map(content: str) -> dict[str, float]:
    """侥幸解析被截断的对象形评分，如 {"scores": {"1": 0.9, "5": 0.7。"""
    import re

    match = re.search(r'"scores"\s*:\s*\{(.*)', content, re.DOTALL)
    if not match:
        return {}
    pairs = re.findall(r'"(\d+)"\s*:\s*(\d+(?:\.\d+)?)', match.group(1))
    return {key: max(0.0, min(1.0, float(value))) for key, value in pairs}


def _resolve_scored_session_id(raw_key: str, sessions: list) -> str:
    """把模型返回的评分键映射回真实会话 ID。

    模型常给键加 "session_id_" 前缀或返回整段描述，直接用键查表会全部落空，
    导致相关性分数静默变成 0。
    """
    key = str(raw_key).strip()
    for session in sessions:
        if key == session.session_id:
            return session.session_id
    # 短数字是候选列表里的 1 起始编号，必须优先于子串匹配
    if key.isdigit() and len(key) <= 3:
        index = int(key) - 1
        if 0 <= index < len(sessions):
            return sessions[index].session_id
    for session in sessions:
        if session.session_id in key:
            return session.session_id
    return key


def _lexical_relevance(query: str, text: str) -> float:
    """本地词面相关性，用于打破 LLM 返回的大量相同分数。"""
    query_text = (query or "").strip().lower()
    candidate = (text or "").strip().lower()
    if not query_text or not candidate:
        return 0.0

    def terms(value: str) -> set[str]:
        words = set(re.findall(r"[a-z0-9_]{2,}", value))
        cjk = "".join(re.findall(r"[\u4e00-\u9fff]", value))
        words.update(cjk[index:index + 2] for index in range(max(len(cjk) - 1, 0)))
        return words

    query_terms = terms(query_text)
    candidate_terms = terms(candidate)
    overlap = (
        len(query_terms & candidate_terms) / len(query_terms)
        if query_terms else 0.0
    )
    sequence = SequenceMatcher(None, query_text, candidate).ratio()
    containment = 1.0 if query_text in candidate else 0.0
    return min(1.0, 0.55 * overlap + 0.30 * sequence + 0.15 * containment)


def _diversify_relevance_scores(query: str, sessions: list, scores: dict[str, float]) -> dict[str, float]:
    """当 LLM 评分几乎完全并列时，用本地词面相关性重新拉开差距。"""
    scored = [session for session in sessions if scores.get(session.session_id, 0.0) > 0]
    if len(scored) < 3:
        return scores
    values = [scores[session.session_id] for session in scored]
    unique_count = len({round(value, 4) for value in values})
    if max(values) - min(values) > 0.15 or unique_count > max(2, len(values) // 3):
        return scores

    local = {
        session.session_id: _lexical_relevance(query, session.requirement or "")
        for session in scored
    }
    if max(local.values()) - min(local.values()) < 0.01:
        return scores
    return {
        session_id: (
            round(0.65 * scores[session_id] + 0.35 * local[session_id], 4)
            if session_id in local
            else scores[session_id]
        )
        for session_id in scores
    }


def _lexical_score_map(query: str, sessions: list) -> dict[str, float]:
    """LLM 不可用或未给出任何分数时，用本地词面匹配保证结果仍有排序依据。"""
    return {
        session.session_id: round(_lexical_relevance(query, session.requirement or ""), 4)
        for session in sessions
    }


@router.post("/search_sessions", response_model=SearchSessionsResponse)
async def search_sessions(
    request: SearchSessionsRequest,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    """
    方案 3：Agent 工具 - 按语义搜索历史会话
    
    支持 agent 在多轮对话中查找对应的历史 session，
    适用于"修复上上轮的登录 bug"、"合并轮1的登录模块和轮3的支付模块"等场景。
    """
    user_id = token.get("sub", "anonymous")
    if not user_id or user_id == "anonymous" or not user_id.isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")
    
    try:
        query = select(ProjectSession).where(
            ProjectSession.user_id == user_id
        )
        # 候选池要大一些，最后再按分数截断；否则老会话永远进不了候选，语义搜索失效
        query = query.order_by(ProjectSession.created_at.desc()).limit(max(request.limit, 50))
        
        result = await db.execute(query)
        sessions = list(result.scalars().all())
        
        # 让 LLM 评估每个 session 的相关性
        from app.utils import call_llm
        
        session_summaries = []
        for index, s in enumerate(sessions, start=1):
            req_preview = s.requirement[:150] + ("..." if len(s.requirement) > 150 else "")
            session_summaries.append(f"{index}. {req_preview}（状态: {s.status}）")

        summaries_text = "\n".join(session_summaries)

        prompt = f"""你是会话匹配助手。根据用户的搜索查询，从历史会话中找出相关的会话并打分。

搜索查询："{request.query}"

历史会话列表（按时间倒序编号，共 {len(sessions)} 条）：
{summaries_text}

只返回相关性大于 0.5 的会话，用编号作为键，分数为 0-1 之间的数字。
严格使用以下 JSON 格式返回，不要其他文字；没有相关会话时返回 {{"scores": {{}}}}：
{{"scores": {{"1": 0.9, "5": 0.7}}}}"""

        scores = {}
        try:
            result_llm = await call_llm(
                model=DEFAULT_FAST_MODEL,
                prompt=prompt,
                temperature=0.1,
                # 每个会话一个 0.0/0.9 分数，按候选数给足预算，避免 JSON 被截断
                max_tokens=max(1000, len(sessions) * 16 + 200),
                api_key_token=request.api_key_token,
            )

            content = result_llm.get("choices", [{}])[0].get("message", {}).get("content", "")
            logger.info(
                "LLM 评分原始输出 | len=%s tail=%r head=%r",
                len(content),
                content[-60:],
                content[:120],
            )

            # 尝试多种解析方式
            import re
            # 尝试 JSON 格式
            # 提示词要求的输出是嵌套对象 {"scores": {...}}；用 [^{}]* 无法跨过
            # 内层花括号，会把合法响应误判为解析失败并丢掉全部相关性分数。
            data = None
            try:
                parsed = json.loads(content)
                if isinstance(parsed, dict) and "scores" in parsed:
                    data = parsed
            except ValueError as exc:
                logger.info("评分 JSON 直接解析失败: %s | head=%r", exc, content[:80])
            if data is None:
                json_match = re.search(r'\{.*"scores".*\}', content, re.DOTALL)
                if json_match:
                    try:
                        data = json.loads(json_match.group())
                    except ValueError as exc:
                        logger.info("评分 JSON 正则解析失败: %s | len=%s", exc, len(content))
                        data = None
            if data is None:
                # 输出被 max_tokens 截断时 JSON 不完整，尽量抢救已完整给出的分数
                rescued_map = _parse_partial_score_map(content)
                if rescued_map:
                    logger.info("评分 JSON 被截断，抢救 %s 个编号分数", len(rescued_map))
                    data = {"scores": rescued_map}
                else:
                    rescued = _parse_partial_scores(content, len(sessions))
                    if rescued:
                        logger.info("评分 JSON 被截断，按位置抢救 %s 个分数", len(rescued))
                        data = {"scores": rescued}
            if data is not None:
                scores_dict = data.get("scores", {})
                logger.info(
                    "评分解析 | type=%s size=%s sessions=%s",
                    type(scores_dict).__name__,
                    len(scores_dict) if hasattr(scores_dict, "__len__") else -1,
                    len(sessions),
                )
                if isinstance(scores_dict, list):
                    # 顺序数组：位置即会话顺序，避免模型回显长 ID 出错
                    for index, score in enumerate(scores_dict[: len(sessions)]):
                        scores[sessions[index].session_id] = max(0, min(1, float(score)))
                elif isinstance(scores_dict, dict):
                    for sid, score in scores_dict.items():
                        # 兼容 {"1": 0.9} 这类按序号返回的字典
                        mapped = _resolve_scored_session_id(sid, sessions)
                        scores[mapped] = max(0, min(1, float(score)))
            else:
                # 尝试简单键值对格式
                for line in content.strip().split("\n"):
                    if ":" in line:
                        parts = line.split(":")
                        raw_id = parts[0].strip()
                        session_id = _resolve_scored_session_id(raw_id, sessions)
                        try:
                            score = float(parts[-1].strip())
                            scores[session_id] = max(0, min(1, score))
                        except ValueError:
                            pass
        except Exception as e:
            logger.warning(f"LLM 评分失败: {e}")

        if not scores:
            scores = _lexical_score_map(request.query, sessions)

        scores = _diversify_relevance_scores(request.query, sessions, scores)

        # 构建结果
        matches = []
        for s in sessions:
            files_generated = s.files_generated or 0
            files_total = max(s.files_total or 0, files_generated)
            matches.append(SessionMatch(
                session_id=s.session_id,
                requirement_preview=s.requirement[:100] + "..." if len(s.requirement) > 100 else s.requirement,
                status=s.status,
                created_at=s.created_at.isoformat() if s.created_at else "",
                files_generated=files_generated,
                files_total=files_total,
                relevance_score=scores.get(s.session_id, 0.0)
            ))
        
        # 按相关性排序，并按请求数量截断
        matches.sort(key=lambda m: m.relevance_score, reverse=True)
        matches = matches[: request.limit]
        
        return SearchSessionsResponse(
            query=request.query,
            matches=matches
        )
        
    except Exception as e:
        logger.error(f"搜索会话失败: {e}", exc_info=True)
        raise HTTPException(status_code=500, detail="搜索失败") from e


@router.get("/sessions")
async def list_user_sessions(
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
    limit: int = Query(50, ge=1, le=50),
):
    user_id = token.get("sub")
    if not user_id or not str(user_id).isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")
    result = await db.execute(
        select(ProjectSession)
        .where(ProjectSession.user_id == str(user_id))
        .order_by(ProjectSession.last_activity_at.desc())
        .limit(min(max(limit, 1), 50))
    )
    return {"sessions": [_session_payload(session) for session in result.scalars().all()]}


def _iso_utc(value: datetime | None) -> str | None:
    """Serialize a DB datetime as UTC with an explicit offset.

    ProjectSession stores naive UTC datetimes; returning them without ``Z``
    makes browsers in UTC+8 parse them as local time and display "8 hours ago".
    """
    if value is None:
        return None
    if value.tzinfo is None:
        value = value.replace(tzinfo=timezone.utc)
    return value.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


def _effective_session_status(session: ProjectSession) -> str:
    """Treat legacy "static passed, runtime pending" rows as completed."""
    if (
        session.status == "failed"
        and (session.files_generated or 0) > 0
        and "静态校验通过" in (session.error_message or "")
    ):
        return "completed"
    return session.status


def _session_payload(session: ProjectSession) -> dict:
    status = _effective_session_status(session)
    # 归一后的已完成会话不应再携带“运行时待验证”等失败文案，否则前端
    # 会同时展示已完成和失败信息，造成状态矛盾。
    error_message = None if status == "completed" and session.status == "failed" else session.error_message
    return {
        "session_id": session.session_id,
        "requirement": session.requirement,
        "status": status,
        "lifecycle_status": session.lifecycle_status,
        "retention_class": session.retention_class,
        "pinned": session.pinned,
        "archived_at": _iso_utc(session.archived_at),
        "purge_after": _iso_utc(session.purge_after),
        "output_dir": session.output_dir,
        "files_generated": session.files_generated,
        "files_total": session.files_total,
        "error_message": error_message,
        "created_at": _iso_utc(session.created_at),
        "updated_at": _iso_utc(session.last_activity_at),
        "completed_at": _iso_utc(getattr(session, "completed_at", None)),
        "reconnectable": status == "running" and session.session_id in _active_tasks
        and not _active_tasks[session.session_id]["gen_task"].done()
        and not _active_tasks[session.session_id].get("connected", True),
        "recovery_note": "仅重连当前进程的存活任务；已消费事件、决策重放和进程重启续跑暂不支持",
    }


@router.get("/sessions/{session_id}")
async def get_user_session(
    session_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    session = await verify_session_ownership(db, session_id, str(token.get("sub", "")))
    return _session_payload(session)


@router.post("/analyze_complexity", response_model=ComplexityAnalysisResponse)
async def analyze_project_complexity(
    request: ComplexityAnalysisRequest,
    token: dict = Depends(verify_token)
):
    from app.agent.dynamic_model_router import get_dynamic_router
    from app.agent.orchestrator import ComplexityAnalyzer

    analyzer = ComplexityAnalyzer()
    complexity = analyzer.analyze(request.requirement)
    # get_assignment 是实例方法，复用单例以让熔断状态反映真实调用情况
    router = await get_dynamic_router()
    assignment = router.get_assignment(complexity.level)

    return ComplexityAnalysisResponse(
        level=complexity.level.value,
        estimated_files=complexity.estimated_files,
        has_frontend=complexity.has_frontend,
        has_backend=complexity.has_backend,
        has_database=complexity.has_database,
        key_technologies=complexity.key_technologies,
        risk_factors=complexity.risk_factors,
        model_assignment={
            "architect": assignment.architect_model,
            "frontend": assignment.frontend_model,
            "backend": assignment.backend_model,
            "reviewer": assignment.reviewer_model,
            "fallback": assignment.fallback_model
        }
    )


@router.get("/snapshots/{session_id}")
async def list_snapshots(
    session_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    from app.agent.git_operations import GitOperations
    git_ops = GitOperations()

    session = await _authorize_snapshot_access(db, session_id, token)

    project_dir = await asyncio.to_thread(
        _locate_snapshot_project_dir, session_id, session.output_dir
    )
    if project_dir is None:
        raise HTTPException(status_code=404, detail=f"项目目录不存在: {session_id}")

    snapshots = await git_ops.list_snapshots(project_dir)
    return {"session_id": session_id, "snapshots": [{"tag": s.tag, "commit": s.commit_hash, "message": s.message, "timestamp": s.timestamp} for s in snapshots]}


@router.post("/rollback/{session_id}")
async def rollback_to_snapshot(
    session_id: str,
    target_tag: str,
    delete_branch: bool = True,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    from app.agent.git_operations import GitOperations
    from app.agent.snapshot_manager import SnapshotManager
    git_ops = GitOperations()
    snapshot_mgr = SnapshotManager(git_ops)

    session = await _authorize_snapshot_access(db, session_id, token)

    project_dir = await asyncio.to_thread(
        _locate_snapshot_project_dir, session_id, session.output_dir
    )
    if project_dir is None:
        raise HTTPException(status_code=404, detail=f"项目目录不存在: {session_id}")

    result = await snapshot_mgr.rollback_to_snapshot(
        project_dir, target_tag, delete_branch
    )

    if result is None:
        raise HTTPException(status_code=404, detail=f"快照不存在: {target_tag}")

    return {
        "success": result.success,
        "previous_tag": result.previous_tag,
        "current_tag": result.current_tag,
        "files_restored": result.files_restored,
        "branch_deleted": result.branch_deleted,
    }


@router.get("/snapshot/diff")
async def diff_snapshots(
    session_id: str,
    from_tag: str,
    to_tag: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    from app.agent.git_operations import GitOperations
    git_ops = GitOperations()

    session = await _authorize_snapshot_access(db, session_id, token)

    project_dir = await asyncio.to_thread(
        _locate_snapshot_project_dir, session_id, session.output_dir
    )
    if project_dir is None:
        raise HTTPException(status_code=404, detail=f"项目目录不存在: {session_id}")

    diff = await git_ops.diff_between_commits(project_dir, from_tag, to_tag)
    return {"session_id": session_id, "from": from_tag, "to": to_tag, "diff": diff[:5000]}


@router.put("/concurrent-limits")
async def update_concurrent_limits(
    role: str,
    new_limit: int,
    token: dict = Depends(verify_admin_token),
):
    from app.utils.dynamic_concurrent import ConcurrentLimitManager
    from app.utils.system_config import system_config_manager

    normalized_role = str(role or "").strip().lower()
    if normalized_role not in ConcurrentLimitManager.SUPPORTED_ROLES:
        raise HTTPException(
            status_code=400,
            detail=(
                "无效的用户角色，可选值："
                + "、".join(sorted(ConcurrentLimitManager.SUPPORTED_ROLES))
            ),
        )
    if new_limit < 1:
        raise HTTPException(status_code=400, detail="限制值必须为正整数")
    if new_limit > ConcurrentLimitManager.MAX_LIMIT:
        raise HTTPException(
            status_code=400,
            detail=f"限制值不能超过 {ConcurrentLimitManager.MAX_LIMIT}",
        )

    username = token.get("sub", "admin")
    record = await system_config_manager.update_concurrent_limit(
        normalized_role, new_limit, username, "API 调用"
    )
    return {"role": normalized_role, "old_limit": record.old_limit, "new_limit": record.new_limit, "changed_by": record.changed_by, "timestamp": record.timestamp.isoformat()}


@router.get("/concurrent-limits")
async def get_concurrent_limits(
    token: dict = Depends(verify_token),
):
    """Read-only alias for clients that probe the limits endpoint directly."""
    from app.utils.system_config import system_config_manager
    recommendations = await system_config_manager.concurrent_mgr.get_recommended_limits()
    return {"recommendations": recommendations}


@router.get("/concurrent-limits/recommended")
async def get_recommended_limits(
    token: dict = Depends(verify_token),
):
    from app.utils.system_config import system_config_manager
    recommendations = await system_config_manager.concurrent_mgr.get_recommended_limits()
    return {"recommendations": recommendations}


@router.get("/concurrent-limits/history")
async def get_limit_change_history(
    limit: int = Query(50, ge=1, le=500),
    token: dict = Depends(verify_token),
):
    from app.utils.system_config import system_config_manager
    history = system_config_manager.get_limit_change_history(limit)
    return {"history": [{"role": r.role, "old_limit": r.old_limit, "new_limit": r.new_limit, "changed_by": r.changed_by, "timestamp": r.timestamp.isoformat()} for r in history]}


@router.get("/cache/stats")
async def get_cache_stats(token: dict = Depends(verify_token)):
    cache = await get_spec_cache()
    return cache.get_stats()


@router.post("/cache/clear")
async def clear_cache(mode: str = "expired", token: dict = Depends(verify_token)):
    cache = await get_spec_cache()
    if mode == "all":
        cleared = cache.clear_all()
    else:
        cleared = cache.clear_expired()
    return {"cleared_count": cleared, "mode": mode}


@router.get("/learning/stats")
async def get_learning_stats(token: dict = Depends(verify_token)):
    learner = await get_feedback_learner()
    return learner.get_learning_stats()


@router.get("/learning/common-errors/{file_type}")
async def get_common_errors(file_type: str, token: dict = Depends(verify_token)):
    learner = await get_feedback_learner()
    return {"errors": learner.get_common_errors(file_type)}


@router.post("/evaluate", response_model=EvaluateResponse)
async def evaluate_project(
    request: EvaluateRequest,
    token: dict = Depends(verify_token),
):
    """需求评价模式 - 只评价不修改，输出分析报告和改进建议"""
    user_id = token.get("sub", "anonymous")
    if not user_id or user_id == "anonymous" or not user_id.isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")

    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    output_dir = request.output_dir or f"./projects/evaluation/{timestamp}_{user_id}"
    await asyncio.to_thread(_validate_project_target, output_dir, user_id)

    logger.info(f"评价请求 | user={user_id} | requirement={request.requirement[:50]}...")

    try:
        orchestrator = OrchestratorAgent(
            output_dir=output_dir,
            evaluation_only=True,
            callback=lambda msg: logger.info(f"Evaluate 进度: {msg[:200]}"),
            api_key_token=request.api_key_token
        )

        result = await orchestrator.generate(requirement=request.requirement)

        return EvaluateResponse(**result)

    except Exception as e:
        logger.exception(f"评价失败: {e}")
        raise HTTPException(status_code=500, detail="评价失败") from e


# ========================================
# 会话管理端点
# ========================================

@router.post("/session/{session_id}/action")
async def session_action_endpoint(
    session_id: str,
    action: str | None = Query(default=None),
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
    payload: dict[str, Any] | None = Body(default=None),
):
    """会话操作（取消、恢复、审批）。

    动作优先从请求体 ``{"action": "cancel"}`` 读取，兼容旧版 query 参数。
    空请求不再隐含 cancel，避免将来新增 pause/resume 时误取消会话。
    """
    user_id = token.get("sub", "anonymous")
    if not user_id or user_id == "anonymous" or not user_id.isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")

    body_action = payload.get("action") if isinstance(payload, dict) else None
    if body_action and action and body_action != action:
        raise HTTPException(
            status_code=400,
            detail=f"action 冲突：请求体为 {body_action}，查询参数为 {action}",
        )
    resolved_action = body_action or action
    allowed_actions = {"cancel", "resume", "approve", "reject"}
    if not isinstance(resolved_action, str) or not resolved_action:
        raise HTTPException(status_code=400, detail="缺少 action，请显式传 {\"action\":\"cancel\"}")
    if resolved_action not in allowed_actions:
        raise HTTPException(status_code=400, detail=f"未知操作: {resolved_action}")

    # 防护：验证会话所有权
    await _verify_session_ownership_or_queue(session_id, user_id, db)

    sm = await get_session_manager()

    if resolved_action == "cancel":
        # 设置 cancel_event 通知正在运行的生成任务停止
        _signal_session_cancel(session_id)
        
        # 取消活跃任务并等待其 finally 清理资源
        await _cancel_active_generation(session_id)
        
        # 删除项目文件（用户已确认取消，释放资源）
        result = await db.execute(
            select(ProjectSession).where(ProjectSession.session_id == session_id)
        )
        session = result.scalar_one_or_none()
        files_deleted = False
        if session and session.output_dir:
            files_deleted = cleanup_session_files(session.output_dir)
            logger.info(f"取消会话 - 清理文件: {session.output_dir} | 成功={files_deleted}")
        
        await sm.cancel_session(session_id)
        
        # 从内存中移除会话状态
        async with sm._lock:
            sm._active_sessions.pop(session_id, None)
        
        # 更新 DB
        if session:
            session.status = "cancelled"
            session.lifecycle_status = "archived"
            session.error_message = "用户取消" if files_deleted else "用户取消（文件清理失败）"
            await db.commit()
        
        # 释放并发计数
        user_role = token.get("role", "user")
        from app.utils.dynamic_concurrent import ConcurrentLimitManager
        _unregister_concurrent_session(
            ConcurrentLimitManager(), user_role, session_id
        )
        return {"status": "cancelled", "session_id": session_id, "files_deleted": files_deleted}
    elif resolved_action == "resume":
        await sm.resume_from_pause(session_id, approved=True)
        return {"status": "resumed", "session_id": session_id}
    elif resolved_action in ("approve", "reject"):
        approved = resolved_action == "approve"
        q = _approval_queues.get(session_id)
        if q:
            await q.put({"approved": approved})
        await sm.resume_from_pause(session_id, approved=approved)
        return {"status": resolved_action, "session_id": session_id}
    raise HTTPException(status_code=400, detail=f"未知操作: {resolved_action}")


@router.post("/session/{session_id}/decision")
async def submit_decision_endpoint(
    session_id: str,
    decisions: dict[str, str],
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    """提交用户架构决策"""
    user_id = token.get("sub", "anonymous")
    if not user_id or user_id == "anonymous" or not user_id.isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")

    # 防护：验证会话所有权
    await _verify_session_ownership_or_queue(session_id, user_id, db)

    q = _decision_queues.get(session_id)
    if q:
        await q.put(decisions)
        logger.info(f"用户 {user_id} 提交决策: session={session_id}, decisions={decisions}")
        return {"status": "submitted", "session_id": session_id, "decisions": decisions}
    else:
        logger.warning(f"决策队列不存在: session={session_id}")
        return {"status": "ignored", "session_id": session_id, "message": "没有等待的决策请求"}


async def _verify_session_ownership_or_queue(session_id: str, user_id: str, db: AsyncSession = None):
    """
    验证用户对会话的访问权限

    内存中的 owner 记录是唯一的会话归属凭证；缺失时不得凭审批/决策队列或
    运行态直接放行，否则任何已认证用户仅凭 session_id 即可操作他人会话，
    此时一律回落到数据库归属校验。
    """
    owner = _pending_stream_owners.get(session_id)
    if owner is not None:
        if owner != str(user_id):
            raise HTTPException(status_code=404, detail="会话不存在或无访问权限")
        return

    if db:
        from .helpers import verify_session_ownership
        await verify_session_ownership(db, session_id, user_id)
        return

    raise HTTPException(status_code=404, detail="会话不存在或无访问权限")


async def _authorize_snapshot_access(db: AsyncSession, session_id: str, token: dict) -> ProjectSession:
    """快照端点统一鉴权：拒绝路径穿越并按会话归属校验。

    返回会话记录，调用方可据此拿到真实 output_dir 定位快照目录。
    """
    user_id = str(token.get("sub", ""))
    if not user_id or user_id == "anonymous":
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")

    # session_id 会拼进文件路径，拒绝任何含路径分隔或回溯的取值
    if not session_id or session_id in (".", "..") or Path(session_id).name != session_id:
        raise HTTPException(status_code=400, detail="非法的会话 ID")

    return await verify_session_ownership(db, session_id, user_id)


@router.delete("/sessions/{session_id}")
async def delete_session_endpoint(
    session_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    """删除会话"""
    user_id = token.get("sub")
    if not user_id:
        raise HTTPException(status_code=401, detail="未授权")

    result = await db.execute(
        sql_delete(ProjectSession).where(
            and_(
                ProjectSession.session_id == session_id,
                ProjectSession.user_id == int(user_id)
            )
        )
    )
    await db.commit()

    if result.rowcount == 0:
        raise HTTPException(status_code=404, detail="会话不存在")

    # 停止运行中的生成任务并清理内存态，避免任务继续写文件或回写已删除会话
    _signal_session_cancel(session_id)
    await _cancel_active_generation(session_id)
    await _cleanup_session_queues(session_id)

    sm = await get_session_manager()
    async with sm._lock:
        sm._active_sessions.pop(session_id, None)

    from app.utils.dynamic_concurrent import ConcurrentLimitManager
    _unregister_concurrent_session(
        ConcurrentLimitManager(), token.get("role", "user"), session_id
    )

    # 清理会话文件
    # session_id 虽然来自数据库，但历史数据可能包含遍历字符；只允许清理
    # 各基准目录下的一级子目录，避免越界删除。
    for base in (
        Path("./projects/orchestrator"),
        Path("./orchestrator"),
        Path("./projects/user_uploads"),
    ):
        session_dir = (base / session_id).resolve()
        base_dir = base.resolve()
        if (
            session_dir.is_relative_to(base_dir)
            and session_dir != base_dir
            and session_dir.exists()
            and session_dir.is_dir()
        ):
            shutil.rmtree(session_dir, ignore_errors=True)

    return {"success": True, "message": "会话已删除"}


async def _aggregate_usage(
    db: AsyncSession,
    model_cls,
    user_id: int,
    today_start,
    month_start,
    messages_per_row: int = 1,
    count_condition=None,
    count_messages: bool = True,
) -> dict[str, Any]:
    """聚合单张历史表的 token 用量；History 与 ChatHistory 共用同一套字段。"""
    totals = await db.execute(
        select(
            func.sum(model_cls.token_usage).label("total_tokens"),
            func.sum(model_cls.prompt_tokens).label("prompt_tokens"),
            func.sum(model_cls.completion_tokens).label("completion_tokens"),
        ).where(model_cls.user_id == user_id)
    )
    total_row = totals.first()
    message_count = 0
    if count_messages:
        count_query = select(func.count(model_cls.id)).where(
            model_cls.user_id == user_id
        )
        if count_condition is not None:
            count_query = count_query.where(count_condition)
        message_count = (await db.execute(count_query)).scalar() or 0

    today = await db.execute(
        select(func.sum(model_cls.token_usage).label("today_tokens")).where(
            model_cls.user_id == user_id, model_cls.created_at >= today_start
        )
    )
    month = await db.execute(
        select(func.sum(model_cls.token_usage).label("month_tokens")).where(
            model_cls.user_id == user_id, model_cls.created_at >= month_start
        )
    )
    by_model = await db.execute(
        select(
            model_cls.model,
            func.sum(model_cls.token_usage).label("model_tokens"),
        )
        .where(model_cls.user_id == user_id, model_cls.model.isnot(None))
        .group_by(model_cls.model)
    )

    total_tokens = (total_row.total_tokens or 0) if total_row else 0
    prompt_tokens = (total_row.prompt_tokens or 0) if total_row else 0
    completion_tokens = (total_row.completion_tokens or 0) if total_row else 0
    # 历史数据里有只写 token_usage、未写 prompt/completion 的记录。
    # 让「总额 = 输入 + 输出」始终成立，避免前端看到三项相加对不上的口径。
    recorded_tokens = prompt_tokens + completion_tokens
    if total_tokens <= 0:
        total_tokens = recorded_tokens
    elif recorded_tokens <= 0:
        # 无法还原输入/输出比例时，把整笔用量记到输出侧，总额保持不变。
        completion_tokens = total_tokens
    elif recorded_tokens < total_tokens:
        completion_tokens += total_tokens - recorded_tokens
    elif recorded_tokens > total_tokens:
        total_tokens = recorded_tokens

    return {
        "total_tokens": total_tokens,
        "prompt_tokens": prompt_tokens,
        "completion_tokens": completion_tokens,
        "total_messages": message_count * messages_per_row,
        "today_tokens": today.scalar() or 0,
        "this_month_tokens": month.scalar() or 0,
        "by_model": {
            row.model: row.model_tokens or 0
            for row in by_model.all()
            if row.model
        },
    }


@router.get("/token-usage", response_model=TokenUsageStatsResponse)
async def get_token_usage_stats(
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    """获取用户 token 使用统计"""
    user_id = token.get("sub", "anonymous")
    if not user_id or user_id == "anonymous" or not user_id.isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份")

    user_id_int = int(user_id)

    try:
        from datetime import datetime

        from app.models.agent_memory import AgentTokenUsage
        from app.models.chat_history import ChatHistory
        from app.models.history import History

        today_start = datetime.utcnow().replace(hour=0, minute=0, second=0, microsecond=0)
        month_start = today_start.replace(day=1)

        # 通用问答写 History，虚拟姬写 ChatHistory；两张表都要计入。
        chat_usage = await _aggregate_usage(
            db, ChatHistory, user_id_int, today_start, month_start
        )
        # History 一行是一轮问答（prompt + response），按两条消息计；
        # 只有回答过模型的记录才有 model，图片缓存等非问答行不计入消息数。
        history_usage = await _aggregate_usage(
            db,
            History,
            user_id_int,
            today_start,
            month_start,
            messages_per_row=2,
            count_condition=History.model.isnot(None),
        )
        # Agent 生成任务的 token 消耗单独记录；一次任务可能产出多个文件，
        # 不属于对话消息，因此不参与 total_messages。
        agent_usage = await _aggregate_usage(
            db,
            AgentTokenUsage,
            user_id_int,
            today_start,
            month_start,
            messages_per_row=0,
            count_messages=False,
        )
        by_model: dict[str, int] = {}
        for usage in (chat_usage, history_usage, agent_usage):
            for model_name, tokens in usage["by_model"].items():
                by_model[model_name] = by_model.get(model_name, 0) + tokens

        return TokenUsageStatsResponse(
            total_tokens=(
                chat_usage["total_tokens"]
                + history_usage["total_tokens"]
                + agent_usage["total_tokens"]
            ),
            prompt_tokens=(
                chat_usage["prompt_tokens"]
                + history_usage["prompt_tokens"]
                + agent_usage["prompt_tokens"]
            ),
            completion_tokens=(
                chat_usage["completion_tokens"]
                + history_usage["completion_tokens"]
                + agent_usage["completion_tokens"]
            ),
            total_messages=chat_usage["total_messages"] + history_usage["total_messages"],
            today_tokens=(
                chat_usage["today_tokens"]
                + history_usage["today_tokens"]
                + agent_usage["today_tokens"]
            ),
            this_month_tokens=(
                chat_usage["this_month_tokens"]
                + history_usage["this_month_tokens"]
                + agent_usage["this_month_tokens"]
            ),
            by_model=by_model
        )

    except Exception as e:
        logger.error(f"获取 token 使用统计失败: {e}")
        return TokenUsageStatsResponse()
