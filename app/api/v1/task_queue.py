"""
任务队列 API (Celery 版本)

提供基于 Celery + Redis 的分布式任务队列功能。
"""
import asyncio
import logging
import uuid
from datetime import timedelta
from typing import Optional

from fastapi import APIRouter, Depends, HTTPException, Query, WebSocket, WebSocketDisconnect
from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from app.celery_app import celery_app
from app.core.time import utcnow_naive
from app.db.database import get_db
from app.models.task import CELERY_STATE_TO_TASK_STATUS, Task
from app.schema.task_schema import TaskCreateRequest, TaskListResponse, TaskResponse
from app.services.unified_state_service import (
    StateConflictError,
    StateNotFoundError,
    StateOwnershipError,
    append_task_event,
    get_owned_task,
    heartbeat_task,
    replay_task_events,
    transition_task,
)
from app.services.websocket_manager import ws_manager
from app.tasks.base import parse_priority, parse_timeout
from app.utils.security import verify_token, verify_token_ws

logger = logging.getLogger(__name__)
router = APIRouter(prefix="/tasks", tags=["任务管理"])

# 内部检查点记账任务不通过 Celery 执行，也不应出现在用户任务队列里。
INTERNAL_TASK_TYPES = {"agent_graph", "agent_model_context"}

# 等待超过该时长的 pending 任务视为丢失，惰性标记为失败以便用户重试。
STALE_PENDING_SECONDS = 600

# 任务类型到 Celery 任务名的唯一映射源；create/retry/recover 三处共用，避免漂移。
TASK_NAMES = {
    "project_generate": "app.tasks.project_tasks.generate_project",
    "code_generate": "app.tasks.code_tasks.generate_code",
    "modify_with_test": "app.tasks.code_tasks.modify_with_test",
    "ppt_generate": "app.tasks.ppt_tasks.generate_ppt",
}

# 已落库任务可能使用与请求契约不同的类型名（如 PPT 走 ppt_generation），
# 重试/恢复按持久化类型派发，避免「不支持的任务类型」。
PERSISTED_TASK_NAMES = {
    **TASK_NAMES,
    "ppt_generation": "app.tasks.ppt_tasks.generate_ppt",
}


def _visible_task_filter():
    """用户任务队列只展示真正会执行的队列任务。"""
    return Task.task_type.notin_(INTERNAL_TASK_TYPES)


async def _fail_stale_pending_tasks(db: AsyncSession, user_id: int) -> None:
    """把长期卡在 pending 的队列任务标记为失败，避免界面永久显示排队。"""
    cutoff = utcnow_naive() - timedelta(seconds=STALE_PENDING_SECONDS)
    stale_tasks = (
        await db.execute(
            select(Task).where(
                Task.user_id == user_id,
                Task.status == "pending",
                Task.updated_at <= cutoff,
                _visible_task_filter(),
            )
        )
    ).scalars().all()
    if not stale_tasks:
        return

    for task in stale_tasks:
        try:
            await transition_task(
                db,
                task.task_id,
                user_id,
                "timeout",
                error_message="任务等待超时（超过 10 分钟未执行），请重试",
            )
        except StateConflictError:
            # 并发清理或 worker 同时推进了状态，跳过即可，避免整个列表 500。
            continue
        await append_task_event(
            db,
            task.task_id,
            user_id,
            "task.timeout",
            status="timeout",
            payload={"reason": "stale_pending", "threshold_seconds": STALE_PENDING_SECONDS},
        )
    await db.commit()
    logger.warning(
        f"标记超时 pending 任务 | user_id={user_id} | count={len(stale_tasks)}"
    )


def _build_task_kwargs(task_type: str, task_id: str, user_id: int, params: dict) -> dict:
    """按任务签名组装业务参数；这些参数必须经 `kwargs=` 下发。"""
    params = params or {}
    kwargs = {"task_id": task_id, "user_id": user_id}
    if task_type == "project_generate":
        kwargs["requirement"] = params.get("requirement", "")
    elif task_type == "code_generate":
        kwargs["prompt"] = params.get("prompt", "")
        kwargs["language"] = params.get("language", "python")
    elif task_type == "modify_with_test":
        kwargs["requirement"] = params.get("requirement", "")
        kwargs["target_files"] = params.get("target_files")
        kwargs["max_retry_loops"] = params.get("max_retry_loops")
    elif task_type in {"ppt_generate", "ppt_generation"}:
        kwargs["request_data"] = params
    return kwargs


def _task_title(task: Task) -> str:
    """派生任务主标题：优先业务主题，落空时返回空串由前端回落到类型名。"""
    params = task.params or {}
    request_data = params.get("request_data") or {}
    candidate = (
        params.get("requirement")
        or params.get("prompt")
        or request_data.get("title")
        or request_data.get("topic")
        or ""
    )
    title = str(candidate).strip()
    return title[:60]


# Celery 运行时状态与任务表词表取值不同（FAILURE/RETRY/REVOKED）。映射表与
# worker 侧写路径共用同一来源，避免读写口径再次分叉（TQ6）。
_CELERY_STATE_TO_STATUS = CELERY_STATE_TO_TASK_STATUS


def _merge_task_runtime_state(task_record, celery_state, celery_info):
    """Merge SQL progress with Celery runtime metadata without losing persisted updates."""
    persisted_status = str(task_record.status or "pending").lower()
    if persisted_status in {"success", "failed", "timeout", "cancelled"}:
        status = persisted_status
    else:
        # 未识别的 Celery 状态保留 DB 口径，避免引入词表外的值
        status = _CELERY_STATE_TO_STATUS.get(
            str(celery_state or "").lower(), persisted_status
        )

    progress = int(task_record.progress or 0)
    progress_message = task_record.progress_message or ""
    if isinstance(celery_info, dict):
        celery_progress = celery_info.get("progress")
        if isinstance(celery_progress, (int, float)):
            progress = max(progress, int(celery_progress))
        celery_message = celery_info.get("message")
        if celery_message:
            progress_message = celery_message
    return status, progress, progress_message


def _read_celery_result(celery_task_id: str):
    """在后台线程读取 Celery 结果状态与详情。

    `AsyncResult.state`/`.info` 的属性访问会触发同步结果后端 RPC，必须在
    事件循环之外执行。
    """
    celery_result = celery_app.AsyncResult(celery_task_id)
    return celery_result.state, celery_result.info


@router.post("", response_model=TaskResponse, summary="创建任务")
async def create_task(
    body: TaskCreateRequest,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    """
    创建异步任务（Celery 驱动）

    支持的任务类型:
    - project_generate: 项目生成
    - code_generate: 代码生成
    - ppt_generate: PPT 生成
    - modify_with_test: 修改+自动测试（P1 新增）
    """
    user_id = int(token.get("sub"))
    task_type = body.task_type.value

    logger.info(f"创建任务请求 | user_id={user_id} | type={task_type}")

    priority_value = parse_priority(body.priority.value)
    timeout_value = parse_timeout(body.timeout)

    celery_task_name = TASK_NAMES.get(task_type)
    if not celery_task_name:
        raise HTTPException(
            status_code=400,
            detail=f"不支持的任务类型：{task_type}"
        )

    task_record = Task(
            task_id=str(uuid.uuid4()),
            task_type=task_type,
            status="pending",
            priority=priority_value,
            timeout=timeout_value,
            params=body.params,
            user_id=user_id,
            input_file_id=body.input_file_id,
            parent_task_id=body.parent_task_id,
            max_retries=3
        )
    db.add(task_record)
    await db.commit()
    await db.refresh(task_record)

    # send_task 会同步连接 broker，放入线程池避免阻塞事件循环。
    try:
        result = await asyncio.to_thread(
            celery_app.send_task,
            celery_task_name,
            kwargs=_build_task_kwargs(task_type, task_record.task_id, user_id, body.params),
            task_id=task_record.task_id,
            priority=priority_value,
            time_limit=timeout_value,
        )
    except Exception as error:
        # 投递失败时不能遗留无 celery_task_id 的 pending 记录，原子标记为失败。
        logger.error(
            f"任务投递失败 | task_id={task_record.task_id} | error={type(error).__name__}"
        )
        await transition_task(
            db,
            task_record.task_id,
            user_id,
            "failed",
            error_message="任务队列不可用，投递失败",
        )
        await db.commit()
        raise HTTPException(status_code=503, detail="任务队列不可用，任务创建失败") from None

    task_record.celery_task_id = result.id
    await db.commit()

    logger.info(f"任务创建成功 | task_id={task_record.task_id} | celery_id={result.id}")

    return TaskResponse(
        task_id=task_record.task_id,
        celery_task_id=result.id,
        task_type=task_record.task_type,
        status="pending",
        priority=priority_value,
        progress=0,
        progress_message="等待中...",
        title=_task_title(task_record),
        result=None,
        error_message=None,
        retry_count=0,
        max_retries=3,
        parent_task_id=task_record.parent_task_id,
        created_at=task_record.created_at.isoformat() if task_record.created_at else "",
        started_at=None,
        completed_at=None
    )


@router.get("/{task_id}", response_model=TaskResponse, summary="查询任务状态")
async def get_task(
    task_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    """查询任务状态和进度"""
    user_id = int(token.get("sub"))

    try:
        task_record = await get_owned_task(db, task_id, user_id)
    except StateNotFoundError as error:
        raise HTTPException(status_code=404, detail=str(error)) from error
    except StateOwnershipError as error:
        raise HTTPException(status_code=403, detail=str(error)) from error

    celery_state = None
    celery_info = None
    if task_record.celery_task_id:
        celery_state, celery_info = await asyncio.to_thread(
            _read_celery_result, task_record.celery_task_id
        )

    status, progress, progress_message = _merge_task_runtime_state(
        task_record, celery_state, celery_info
    )

    return TaskResponse(
        task_id=task_record.task_id,
        celery_task_id=task_record.celery_task_id,
        task_type=task_record.task_type,
        status=status,
        priority=task_record.priority,
        progress=progress,
        progress_message=progress_message,
        title=_task_title(task_record),
        result=task_record.result,
        error_message=task_record.error_message,
        retry_count=task_record.retry_count,
        max_retries=task_record.max_retries,
        parent_task_id=task_record.parent_task_id,
        created_at=task_record.created_at.isoformat() if task_record.created_at else "",
        started_at=task_record.started_at.isoformat() if task_record.started_at else None,
        completed_at=task_record.completed_at.isoformat() if task_record.completed_at else None
    )


@router.get("/{task_id}/events", summary="重放任务事件")
async def get_task_events(
    task_id: str,
    after_sequence: int = Query(0, ge=0),
    limit: int = Query(500, ge=1, le=1000),
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    """从 SQL 事件日志读取断线后的增量事件。"""
    user_id = int(token.get("sub"))
    try:
        events = await replay_task_events(db, task_id, user_id, after_sequence, limit)
    except StateNotFoundError as error:
        raise HTTPException(status_code=404, detail=str(error)) from error
    except StateOwnershipError as error:
        raise HTTPException(status_code=403, detail=str(error)) from error
    return {
        "task_id": task_id,
        "after_sequence": after_sequence,
        "events": [
            {
                "sequence": event.sequence,
                "event_type": event.event_type,
                "status": event.status,
                "progress": event.progress,
                "payload": event.payload_json,
                "created_at": event.created_at.isoformat() if event.created_at else None,
            }
            for event in events
        ],
    }


@router.post("/{task_id}/heartbeat", summary="更新任务 worker lease")
async def task_heartbeat(
    task_id: str,
    worker_id: str = Query(..., min_length=1, max_length=100),
    lease_seconds: int = Query(60, ge=5, le=3600),
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    user_id = int(token.get("sub"))
    try:
        task = await heartbeat_task(
            db, task_id, user_id, worker_id, utcnow_naive() + timedelta(seconds=lease_seconds)
        )
        await db.commit()
    except StateNotFoundError as error:
        raise HTTPException(status_code=404, detail=str(error)) from error
    except StateOwnershipError as error:
        raise HTTPException(status_code=403, detail=str(error)) from error
    except StateConflictError as error:
        raise HTTPException(status_code=409, detail=str(error)) from error
    return {"task_id": task.task_id, "worker_id": task.worker_id, "lease_until": task.lease_until.isoformat()}


@router.get("", response_model=TaskListResponse, summary="列出任务")
async def list_tasks(
    page: int = Query(1, ge=1, description="页码"),
    page_size: int = Query(20, ge=1, le=100, description="每页数量"),
    status: Optional[str] = Query(None, description="状态筛选"),
    task_type: Optional[str] = Query(None, description="类型筛选"),
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    """列出用户的任务"""
    user_id = int(token.get("sub"))

    # 惰性清理长期未执行的 pending，保证列表与统计反映真实可处理状态。
    await _fail_stale_pending_tasks(db, user_id)

    query = select(Task).where(Task.user_id == user_id, _visible_task_filter())

    if status:
        query = query.where(Task.status == status)
    if task_type:
        query = query.where(Task.task_type == task_type)

    count_query = select(func.count()).select_from(query.subquery())
    total_result = await db.execute(count_query)
    total = total_result.scalar() or 0

    query = query.order_by(Task.created_at.desc())
    query = query.offset((page - 1) * page_size).limit(page_size)

    result = await db.execute(query)
    tasks = result.scalars().all()

    return TaskListResponse(
        total=total,
        tasks=[
            TaskResponse(
                task_id=t.task_id,
                celery_task_id=t.celery_task_id,
                task_type=t.task_type,
                status=t.status,
                priority=t.priority,
                progress=t.progress,
                progress_message=t.progress_message,
                title=_task_title(t),
                result=t.result,
                error_message=t.error_message,
                retry_count=t.retry_count,
                max_retries=t.max_retries,
                parent_task_id=t.parent_task_id,
                created_at=t.created_at.isoformat() if t.created_at else "",
                started_at=t.started_at.isoformat() if t.started_at else None,
                completed_at=t.completed_at.isoformat() if t.completed_at else None
            )
            for t in tasks
        ],
        page=page,
        page_size=page_size
    )


@router.delete("/{task_id}", status_code=204, summary="取消任务")
async def cancel_task(
    task_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    """取消运行中的任务"""
    user_id = int(token.get("sub"))

    result = await db.execute(
        select(Task).where(Task.task_id == task_id)
    )
    task_record = result.scalar_one_or_none()

    if not task_record:
        raise HTTPException(status_code=404, detail="任务不存在")

    if task_record.user_id != user_id:
        raise HTTPException(status_code=403, detail="无权取消此任务")

    if task_record.status not in ["pending", "running", "retrying"]:
        raise HTTPException(
            status_code=400,
            detail=f"任务状态为 {task_record.status}，无法取消"
        )

    if task_record.celery_task_id:
        # control.revoke 是同步 control 消息 RPC，放入线程池。
        await asyncio.to_thread(
            celery_app.control.revoke,
            task_record.celery_task_id,
            terminate=True,
            signal="SIGTERM",
        )

    task_record.status = "cancelled"
    task_record.completed_at = task_record.completed_at or utcnow_naive()
    await append_task_event(db, task_id, user_id, "task.cancelled", status="cancelled")
    await db.commit()

    logger.info(f"任务取消成功 | task_id={task_id}")


@router.post("/{task_id}/retry", response_model=TaskResponse, summary="重试任务")
async def retry_task(
    task_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    """重试失败的任务"""
    user_id = int(token.get("sub"))

    result = await db.execute(
        select(Task).where(Task.task_id == task_id)
    )
    task_record = result.scalar_one_or_none()

    if not task_record:
        raise HTTPException(status_code=404, detail="任务不存在")

    if task_record.user_id != user_id:
        raise HTTPException(status_code=403, detail="无权重试此任务")

    if task_record.status not in {"failed", "timeout"}:
        raise HTTPException(
            status_code=400,
            detail=f"任务状态为 {task_record.status}，无需重试"
        )

    # 先确认存在 Celery 映射，避免状态已置 pending 却无任务派发的幽灵任务。
    celery_task_name = PERSISTED_TASK_NAMES.get(task_record.task_type)
    if not celery_task_name:
        raise HTTPException(
            status_code=400,
            detail=f"不支持的任务类型：{task_record.task_type}"
        )

    task_record.status = "pending"
    task_record.retry_count = 0
    task_record.error_message = None
    task_record.progress = 0

    # 重试必须使用新的 Celery ID：复用旧 ID 会让结果后端与历史执行混淆。
    result = await asyncio.to_thread(
        celery_app.send_task,
        celery_task_name,
        kwargs=_build_task_kwargs(
            task_record.task_type, task_record.task_id, user_id, task_record.params
        ),
        priority=task_record.priority,
        time_limit=task_record.timeout,
    )
    task_record.celery_task_id = result.id

    await db.commit()

    logger.info(f"任务重试成功 | task_id={task_id}")

    return TaskResponse(
        task_id=task_record.task_id,
        celery_task_id=task_record.celery_task_id,
        task_type=task_record.task_type,
        status="pending",
        priority=task_record.priority,
        progress=0,
        progress_message="等待重试...",
        result=None,
        error_message=None,
        retry_count=0,
        max_retries=task_record.max_retries,
        parent_task_id=task_record.parent_task_id,
        created_at=task_record.created_at.isoformat() if task_record.created_at else "",
        started_at=None,
        completed_at=None
    )


@router.post("/{task_id}/recover", response_model=TaskResponse, summary="恢复任务")
async def recover_task(
    task_id: str,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
):
    """将可恢复终态任务切换为 pending，并记录恢复事件。"""
    user_id = int(token.get("sub"))
    try:
        task_record = await get_owned_task(db, task_id, user_id)
        if task_record.status not in {"failed", "timeout", "cancelled"}:
            raise HTTPException(status_code=400, detail=f"任务状态为 {task_record.status}，无法恢复")
        # 同样先确认 Celery 映射，避免只改状态不派发的幽灵任务。
        celery_task_name = PERSISTED_TASK_NAMES.get(task_record.task_type)
        if not celery_task_name:
            raise HTTPException(
                status_code=400,
                detail=f"不支持的任务类型：{task_record.task_type}"
            )
        await transition_task(db, task_id, user_id, "pending", progress=0, error_message=None, allow_recovery=True)
        await append_task_event(db, task_id, user_id, "task.recovered", status="pending")
        result = await asyncio.to_thread(
            celery_app.send_task,
            celery_task_name,
            kwargs=_build_task_kwargs(
                task_record.task_type, task_record.task_id, user_id, task_record.params
            ),
            priority=task_record.priority,
            time_limit=task_record.timeout,
        )
        task_record.celery_task_id = result.id
        await db.commit()
    except StateNotFoundError as error:
        raise HTTPException(status_code=404, detail=str(error)) from error
    except StateOwnershipError as error:
        raise HTTPException(status_code=403, detail=str(error)) from error
    except StateConflictError as error:
        raise HTTPException(status_code=409, detail=str(error)) from error
    return TaskResponse(
        task_id=task_record.task_id,
        celery_task_id=task_record.celery_task_id,
        task_type=task_record.task_type,
        status=task_record.status,
        priority=task_record.priority,
        progress=task_record.progress or 0,
        progress_message="等待恢复...",
        result=task_record.result,
        error_message=task_record.error_message,
        retry_count=task_record.retry_count,
        max_retries=task_record.max_retries,
        parent_task_id=task_record.parent_task_id,
        created_at=task_record.created_at.isoformat() if task_record.created_at else "",
        started_at=task_record.started_at.isoformat() if task_record.started_at else None,
        completed_at=task_record.completed_at.isoformat() if task_record.completed_at else None,
    )


@router.websocket("/ws/{user_id}")
async def task_websocket(websocket: WebSocket, user_id: int):
    """
    WebSocket 连接用于实时任务状态推送

    连接后会自动接收该用户所有任务的状态更新。

    握手时需携带 `?token=<access_token>`，token 主体必须与路径 user_id 一致，
    否则拒绝连接，避免任意连接者订阅他人任务推送。
    """
    access_token = websocket.query_params.get("token", "")
    valid, payload, close_code, reason = await verify_token_ws(access_token)
    if not valid or not payload:
        await websocket.close(code=close_code or 1008, reason=reason or "未授权")
        logger.warning(f"WebSocket 认证失败: user_id={user_id} | reason={reason}")
        return

    if str(payload.get("sub")) != str(user_id):
        await websocket.close(code=1008, reason="无权订阅其他用户的任务")
        logger.warning(
            f"WebSocket 越权订阅被拒绝: path_user_id={user_id} | token_sub={payload.get('sub')}"
        )
        return

    await ws_manager.connect(user_id, websocket)
    try:
        while True:
            data = await websocket.receive_text()
            if data == "ping":
                await websocket.send_text("pong")
    except WebSocketDisconnect:
        await ws_manager.disconnect(user_id)
        logger.info(f"WebSocket disconnected: user_id={user_id}")
