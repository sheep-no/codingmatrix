import asyncio
import json
import logging
import shutil
import tempfile
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path

from fastapi import APIRouter, Depends, HTTPException, Query, Request
from fastapi.responses import FileResponse
from sqlalchemy import and_, delete, func, select
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.ext.asyncio import AsyncSession
from starlette.background import BackgroundTask

from app.agent import OrchestratorAgent
from app.agent.workflow_registry import (
    build_legacy_workflow,
    get_legacy_result,
    run_workflow,
)
from app.db.database import get_db
from app.db.models import ProjectSession
from app.models.saved_project import SavedProject
from app.schema.codeRequest import GenerateRequest, GenerateResponse
from app.utils.security import verify_token

from .helpers import (
    _cleanup_temp_dir,
    _collect_files,
    _create_zip_archive_safe,
    _validate_project_path,
    materialize_imported_project,
)
from .project_config import (
    MAX_SAVED_PROJECTS_PER_USER,
    PROJECT_MIME_TYPES,
)
from .schemas import (
    ImportProjectFilesRequest,
    LoadProjectResponse,
    ProjectListResponse,
    SaveProjectRequest,
    SaveProjectResponse,
)

logger = logging.getLogger(__name__)
router = APIRouter()

# The synchronous endpoint must answer before common 300s client/proxy deadlines.
# Callers can still request a shorter timeout; this is only the server-side cap.
SYNC_GENERATE_DEADLINE_SECONDS = 240.0


def _orchestrator_steps(result: dict) -> list[dict]:
    """Convert generated files into the step list expected by sync clients."""
    steps: list[dict] = []
    for item in result.get("files") or []:
        if not isinstance(item, dict) or not item.get("path"):
            continue
        if item.get("skipped"):
            status = "skipped"
        elif item.get("success", True):
            status = "completed"
        else:
            status = "failed"
        steps.append({
            "type": "file",
            "content": item["path"],
            "status": status,
        })
    if not steps:
        steps.append({
            "type": "final",
            "content": "项目生成完成",
        })
    return steps


def _normalize_orchestrator_validation(result: dict) -> dict:
    """Keep the legacy ``validation.runnable`` contract for sync clients."""
    raw = result.get("validation")
    validation = dict(raw) if isinstance(raw, dict) else {}
    validation.setdefault(
        "runnable",
        bool(validation.get("is_valid", result.get("success", False))),
    )
    validation.setdefault("errors", result.get("errors") or [])
    validation.setdefault("warnings", result.get("warnings") or [])
    return validation


async def _record_generate_session(
    db: AsyncSession,
    *,
    user_id: str,
    session_id: str,
    requirement: str,
    output_dir: str,
    status: str,
    files_generated: int = 0,
    files_total: int = 0,
    error_message: str | None = None,
) -> None:
    """Upsert the ``ProjectSession`` row behind a synchronous ``/generate`` run.

    The row is written as ``running`` before generation starts so that clients
    can query the session while the synchronous request is still in flight, then
    updated to its terminal state when the run finishes.
    """
    if db is None or not hasattr(db, "execute"):
        return
    try:
        result = await db.execute(
            select(ProjectSession).where(
                ProjectSession.user_id == str(user_id),
                ProjectSession.session_id == session_id,
            )
        )
        session = result.scalar_one_or_none()
        if session is None:
            session = ProjectSession(
                session_id=session_id,
                user_id=str(user_id),
                requirement=requirement,
                output_dir=output_dir,
                status=status,
            )
            db.add(session)
        else:
            session.requirement = requirement
            session.output_dir = output_dir
            session.status = status
        session.error_message = error_message
        session.last_activity_at = datetime.now(timezone.utc)
        if status == "running":
            session.completed_at = None
            session.lifecycle_status = "active"
        if status in {"completed", "failed", "cancelled"}:
            session.completed_at = datetime.now(timezone.utc)
            session.lifecycle_status = "terminal"
        if status == "completed":
            # 同步生成结果，避免会话列表把成功任务展示成 0 个文件。
            session.files_generated = files_generated
            session.files_total = files_total or files_generated
        await db.commit()
    except SQLAlchemyError:
        await db.rollback()
        logger.exception(
            "记录生成会话失败 | user_id=%s | session_id=%s", user_id, session_id
        )


@router.post("/generate", response_model=GenerateResponse)
async def generate_project(
        req: GenerateRequest,
        token: dict = Depends(verify_token),
        request: Request = None,
        db: AsyncSession = Depends(get_db),
):
    user_id = token.get("sub", "anonymous")
    if not user_id or user_id == "anonymous" or not str(user_id).isdigit():
        raise HTTPException(status_code=403, detail="无效的用户身份，请重新登录")
    # 使用毫秒级时间戳 + UUID 前 8 位避免并发同秒冲突
    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S_%f")[:-3]
    unique_id = uuid.uuid4().hex[:8]
    # session_id 改为可选：客户端未传时用服务端生成的唯一 ID，并在响应中返回。
    session_id = req.session_id or f"{timestamp}_{unique_id}"
    output_dir = f"{user_id}/{timestamp}_{unique_id}_{user_id}"
    project_name = Path(output_dir).name
    effective_timeout = min(
        float(req.timeout_seconds), SYNC_GENERATE_DEADLINE_SECONDS
    )

    def empty_callback(msg: str):
        pass

    await _record_generate_session(
        db,
        user_id=str(user_id),
        session_id=session_id,
        requirement=req.requirement,
        output_dir=output_dir,
        status="running",
    )

    # 创建取消事件：客户端断开连接时设置
    cancel_event = asyncio.Event()
    disconnect_task = None

    async def _watch_disconnect():
        """监听客户端断开连接，设置取消事件"""
        try:
            while not cancel_event.is_set():  # pragma: no branch - 循环退出直达函数末尾
                if await request.is_disconnected():
                    cancel_event.set()
                    logger.info(f"客户端断开连接，设置取消事件 | user_id={user_id}")
                    break
                await asyncio.sleep(1.0)
        except Exception:
            pass

    try:
        # Build the agent inside the guarded block so provider/config failures are
        # persisted against the session and returned with an actionable message.
        agent = OrchestratorAgent(
            output_dir=output_dir,
            enable_review=req.enable_review,
            enable_validation=req.enable_validation,
            enable_error_recovery=req.enable_error_recovery,
            spec_first=req.spec_first,
            dependency_graph=req.dependency_graph,
            callback=empty_callback,
            session_id=session_id,
            api_key_token=req.api_key_token,
            provider_id=req.provider_id,
            cancel_event=cancel_event,
        )
        disconnect_task = asyncio.create_task(_watch_disconnect())

        task_id = session_id

        async def run_generate(_state):
            return await agent.generate(requirement=req.requirement)

        # Sync generation uses the same OrchestratorAgent pipeline as streaming.
        # The workflow wrapper keeps session persistence and cancellation intact.
        workflow = build_legacy_workflow("generate", "/generate", run_generate)
        # A sync request must eventually release the client. Without this
        # deadline a slow/looping agent can hold the connection until the proxy
        # gives up while the generation keeps consuming resources.
        state = await asyncio.wait_for(
            run_workflow(
                workflow,
                session_id=session_id,
                task_id=task_id,
                metadata={
                    "requirement": req.requirement,
                    "output_dir": output_dir,
                    "provider_id": getattr(req, "provider_id", None),
                },
                db=db,
                user_id=int(user_id),
            ),
            timeout=effective_timeout,
        )
        result = get_legacy_result(state)
        validation = _normalize_orchestrator_validation(result)

        if result.get("cancelled") or result.get("cancelled_by_user"):
            await _record_generate_session(
                db,
                user_id=str(user_id),
                session_id=session_id,
                requirement=req.requirement,
                output_dir=output_dir,
                status="cancelled",
                error_message="客户端断开或请求已取消",
            )
            raise HTTPException(
                status_code=409,
                detail={
                    "message": "生成已取消",
                    "output_dir": project_name,
                },
            )

        if not validation["runnable"]:
            raise HTTPException(
                status_code=400,
                detail={
                    "message": "项目生成完成但验证未通过",
                    "validation": validation,
                    "output_dir": project_name
                }
            )

        total_files_created = int(result.get("total_files_created") or 0)
        await _record_generate_session(
            db,
            user_id=str(user_id),
            session_id=session_id,
            requirement=req.requirement,
            output_dir=output_dir,
            status="completed",
            files_generated=total_files_created,
            files_total=total_files_created,
        )
        return GenerateResponse(
            success=True,
            session_id=session_id,
            output_dir=project_name,
            total_files_created=total_files_created,
            steps=_orchestrator_steps(result),
            validation=validation,
        )

    except HTTPException as exc:
        detail = exc.detail
        if isinstance(detail, dict):
            detail = detail.get("message") or str(detail)
        await _record_generate_session(
            db,
            user_id=str(user_id),
            session_id=session_id,
            requirement=req.requirement,
            output_dir=output_dir,
            status="failed",
            error_message=str(detail),
        )
        raise
    except asyncio.TimeoutError as e:
        cancel_event.set()
        timeout_message = (
            f"生成超时（超过 {effective_timeout:g} 秒），"
            "请改用流式生成查看进度，或选择更快的模型后重试"
        )
        await _record_generate_session(
            db,
            user_id=str(user_id),
            session_id=session_id,
            requirement=req.requirement,
            output_dir=output_dir,
            status="failed",
            error_message=timeout_message,
        )
        logger.warning(
            "项目生成超时 | user_id=%s | session_id=%s | timeout=%ss",
            user_id,
            session_id,
            effective_timeout,
        )
        raise HTTPException(
            status_code=504,
            detail={
                "message": timeout_message,
                "output_dir": project_name,
            },
        ) from e
    except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
        error_text = str(e)
        provider_missing = (
            "is not configured" in error_text
            or "All providers failed" in error_text
            or "UserAPIKeyNotFoundError" in error_text
            or "用户 API Key" in error_text
        )
        user_message = (
            "未配置可用的模型服务，请在 API Key 管理中配置可用的供应商 Key 后重试"
            if provider_missing
            else "项目生成失败"
        )
        await _record_generate_session(
            db,
            user_id=str(user_id),
            session_id=session_id,
            requirement=req.requirement,
            output_dir=output_dir,
            status="failed",
            error_message=user_message,
        )
        logger.exception(
            f"项目生成失败 | user_id={user_id} | session_id={session_id}"
        )
        raise HTTPException(
            status_code=503 if provider_missing else 500,
            detail={
                "message": user_message,
                "output_dir": Path(output_dir).name
            }
        ) from e
    finally:
        cancel_event.set()
        if disconnect_task is not None:
            disconnect_task.cancel()
            try:
                await disconnect_task
            except asyncio.CancelledError:
                pass


@router.get("/generate/download/{project_path:path}")
async def download_project(
        project_path: str,
        token: dict = Depends(verify_token)
):
    user_id = token.get("sub", "anonymous")
    logger.info(f"下载请求 | 用户: {user_id} | 项目: {project_path}")
    start_time = time.time()

    project_dir = _validate_project_path(project_path, user_id)

    temp_dir = tempfile.mkdtemp()

    zip_filename = f"{project_dir.name}.zip"
    zip_filepath = Path(temp_dir) / zip_filename

    logger.info(f"开始压缩 | 文件夹: {project_dir.name} | 目标: {zip_filename}")

    success = await asyncio.to_thread(_create_zip_archive_safe, project_dir, zip_filepath)

    if not success or not zip_filepath.exists():
        shutil.rmtree(temp_dir, ignore_errors=True)
        raise HTTPException(status_code=500, detail="创建压缩包失败")

    zip_size = zip_filepath.stat().st_size
    elapsed = time.time() - start_time
    logger.info(f"下载准备就绪 | 项目: {project_dir.name} | 大小: {zip_size / 1024:.1f}KB | 耗时: {elapsed:.2f}s")

    return FileResponse(
        path=str(zip_filepath),
        filename=zip_filename,
        media_type="application/zip",
        headers={
            "Content-Disposition": f'attachment; filename="{zip_filename}"'
        },
        background=BackgroundTask(
            lambda: _cleanup_temp_dir(temp_dir, project_dir.name)
        )
    )


@router.get("/generate/files")
async def get_project_files(
    project_path: str,
    token: dict = Depends(verify_token)
):
    user_id = token.get("sub", "anonymous")
    start_time = time.time()
    logger.info(f"获取项目文件列表 | 用户：{user_id} | 项目：{project_path}")
    
    project_dir = _validate_project_path(project_path, user_id)

    files = []
    skipped_dirs = 0
    skipped_files = 0

    async for file_info in _collect_files(project_dir):
        files.append(file_info)
    
    priority_files = ['README.md', 'index.html', 'main.py', 'package.json', 'requirements.txt']
    
    def sort_key(file):
        path = file['path']
        name = file['name']
        for i, priority in enumerate(priority_files):
            if path == priority or name == priority:
                return (0, i, path, name)
        return (1, 0, path, name)
    
    files.sort(key=sort_key)
    
    elapsed = time.time() - start_time
    logger.info(f"返回文件列表 | 文件数：{len(files)} | 跳过目录：{skipped_dirs} | 跳过文件：{skipped_files} | 耗时：{elapsed:.3f}s")
    
    return {
        'project': project_path,
        'total': len(files),
        'skipped_dirs': skipped_dirs,
        'skipped_files': skipped_files,
        'files': files
    }

@router.get("/generate/read")
async def read_project_file(
    project_path: str,
    file_path: str,
    token: dict = Depends(verify_token)
):
    user_id = token.get("sub", "anonymous")
    logger.info(f"读取项目文件 | 用户：{user_id} | 项目：{project_path} | 文件：{file_path}")

    project_dir = _validate_project_path(project_path, user_id)

    target_file = (project_dir / file_path).resolve()

    if not target_file.is_relative_to(project_dir):
        logger.warning(f"路径越界 | 用户: {user_id} | 尝试访问: {target_file}")
        raise HTTPException(status_code=403, detail="无权访问该文件")

    if not target_file.exists():
        raise HTTPException(status_code=404, detail="文件不存在")

    if not target_file.is_file():
        raise HTTPException(status_code=400, detail="不是有效的文件")

    suffix = target_file.suffix.lower()
    mime_type = PROJECT_MIME_TYPES.get(suffix, 'text/plain')

    try:
        content = target_file.read_text(encoding='utf-8')
    except UnicodeDecodeError:
        content = "[二进制文件，无法显示]"
    except Exception as e:
        logger.error(f"读取文件失败 | 文件：{target_file} | 错误：{e!s}", exc_info=True)
        raise HTTPException(status_code=500, detail="读取文件失败") from e

    stat = target_file.stat()

    return {
        'project': project_path,
        'file_path': file_path,
        'name': target_file.name,
        'mime_type': mime_type,
        'size': stat.st_size,
        'modified': datetime.fromtimestamp(stat.st_mtime).isoformat(),
        'content': content
    }

@router.delete("/generate/file")
async def delete_project_file(
    project_path: str,
    file_path: str,
    token: dict = Depends(verify_token)
):
    user_id = token.get("sub", "anonymous")
    logger.info(f"删除项目文件 | 用户：{user_id} | 项目：{project_path} | 文件：{file_path}")

    project_dir = _validate_project_path(project_path, user_id)

    target_file = (project_dir / file_path).resolve()

    if not target_file.is_relative_to(project_dir):
        logger.warning(f"路径越界 | 用户: {user_id} | 尝试访问: {target_file}")
        raise HTTPException(status_code=403, detail="无权访问该文件")

    if not target_file.exists():
        raise HTTPException(status_code=404, detail="文件不存在")

    if not target_file.is_file():
        raise HTTPException(status_code=400, detail="不是有效的文件")

    try:
        target_file.unlink()
        logger.info(f"文件已删除 | 文件：{target_file}")
        return {'status': 'deleted', 'file_path': file_path}
    except Exception as e:
        logger.error(f"删除文件失败 | 文件：{target_file} | 错误：{e!s}", exc_info=True)
        raise HTTPException(status_code=500, detail="删除文件失败") from e


@router.post("/import-files")
async def import_project_files(
    request: ImportProjectFilesRequest,
    token: dict = Depends(verify_token),
):
    user_id = token.get("sub")
    if not user_id or user_id == "anonymous":
        raise HTTPException(status_code=401, detail="无效的用户令牌")
    try:
        return materialize_imported_project(
            str(user_id),
            [{"path": item.path, "content": item.content} for item in request.files],
            project_name=request.project_name,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.post("/save", response_model=SaveProjectResponse)
async def save_project(
    request: SaveProjectRequest,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    user_id = token.get("sub")
    if not user_id:
        raise HTTPException(status_code=401, detail="无效的用户令牌")

    logger.info(f"保存项目 | user_id={user_id} | name={request.name}")

    try:
        try:
            json.loads(request.project_data)
        except (json.JSONDecodeError, ValueError) as e:
            raise HTTPException(status_code=400, detail=f"project_data 必须是有效的 JSON 格式：{e!s}") from e

        count_result = await db.execute(
            select(func.count()).select_from(SavedProject).where(
                SavedProject.user_id == user_id
            )
        )
        current_count = count_result.scalar() or 0

        if current_count >= MAX_SAVED_PROJECTS_PER_USER:
            raise HTTPException(
                status_code=400,
                detail=f"已达到保存项目上限（{MAX_SAVED_PROJECTS_PER_USER}个）。请先删除不需要的项目后再保存。"
            )

        saved_project = SavedProject(
            user_id=user_id,
            name=request.name,
            description=request.description,
            project_path=request.project_path,
            project_data=request.project_data,
            # 模型只给 updated_at 配了 onupdate，新建行会留空，前端日期显示为空。
            updated_at=datetime.now(timezone.utc),
        )
        db.add(saved_project)
        await db.commit()
        await db.refresh(saved_project)

        logger.info(f"项目保存成功 | user_id={user_id} | project_id={saved_project.id}")

        return SaveProjectResponse(
            id=saved_project.id,
            name=saved_project.name,
            description=saved_project.description,
            project_path=saved_project.project_path,
            created_at=saved_project.created_at,
            message="项目保存成功"
        )

    except HTTPException:
        raise
    except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
        logger.exception(f"保存项目异常 | user_id={user_id} | error={e!s}")
        raise HTTPException(status_code=500, detail="保存项目失败") from e

@router.get("/saved", response_model=ProjectListResponse)
async def list_saved_projects(
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db),
    offset: int = Query(0, ge=0),
    limit: int = Query(50, ge=1, le=100),
):
    user_id = token.get("sub")
    if not user_id:
        raise HTTPException(status_code=401, detail="无效的用户令牌")

    try:
        count_result = await db.execute(
            select(func.count()).select_from(SavedProject).where(
                SavedProject.user_id == user_id
            )
        )
        total = count_result.scalar() or 0

        result = await db.execute(
            select(SavedProject)
            .where(SavedProject.user_id == user_id)
            .order_by(
                func.coalesce(
                    SavedProject.updated_at, SavedProject.created_at
                ).desc()
            )
            .offset(offset)
            .limit(limit)
        )
        projects = result.scalars().all()

        project_list = [
            {
                "id": p.id,
                "name": p.name,
                "description": p.description,
                "project_path": p.project_path,
                "created_at": p.created_at.isoformat() if p.created_at else None,
                "updated_at": (
                    (p.updated_at or p.created_at).isoformat()
                    if (p.updated_at or p.created_at)
                    else None
                )
            }
            for p in projects
        ]

        logger.info(f"获取保存项目列表 | user_id={user_id} | count={len(project_list)}")

        return ProjectListResponse(
            projects=project_list,
            total=total,
            max_allowed=MAX_SAVED_PROJECTS_PER_USER
        )

    except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
        logger.exception(f"获取项目列表异常 | user_id={user_id} | error={e!s}")
        raise HTTPException(status_code=500, detail="获取项目列表失败") from e

@router.get("/saved/{project_id}", response_model=LoadProjectResponse)
async def load_saved_project(
    project_id: int,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    user_id = token.get("sub")
    if not user_id:
        raise HTTPException(status_code=401, detail="无效的用户令牌")

    try:
        result = await db.execute(
            select(SavedProject).where(
                and_(
                    SavedProject.id == project_id,
                    SavedProject.user_id == user_id
                )
            )
        )
        project = result.scalar_one_or_none()

        if not project:
            raise HTTPException(status_code=404, detail="项目不存在")

        logger.info(f"加载保存项目 | user_id={user_id} | project_id={project_id}")

        return LoadProjectResponse(
            id=project.id,
            name=project.name,
            description=project.description,
            project_path=project.project_path,
            project_data=project.project_data,
            created_at=project.created_at,
            updated_at=project.updated_at
        )

    except HTTPException:
        raise
    except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
        logger.exception(f"加载项目异常 | user_id={user_id} | error={e!s}")
        raise HTTPException(status_code=500, detail="加载项目失败") from e

@router.delete("/saved/{project_id}")
async def delete_saved_project(
    project_id: int,
    token: dict = Depends(verify_token),
    db: AsyncSession = Depends(get_db)
):
    user_id = token.get("sub")
    if not user_id:
        raise HTTPException(status_code=401, detail="无效的用户令牌")

    try:
        result = await db.execute(
            delete(SavedProject).where(
                and_(
                    SavedProject.id == project_id,
                    SavedProject.user_id == user_id
                )
            )
        )
        await db.commit()

        if result.rowcount == 0:
            raise HTTPException(status_code=404, detail="项目不存在")

        logger.info(f"删除保存项目 | user_id={user_id} | project_id={project_id}")

        return {"status": "deleted", "project_id": project_id}

    except HTTPException:
        raise
    except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
        logger.exception(f"删除项目异常 | user_id={user_id} | error={e!s}")
        raise HTTPException(status_code=500, detail="删除项目失败") from e
