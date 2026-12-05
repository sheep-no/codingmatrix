import asyncio
import json
import logging
import os
import re
import shutil
import zipfile
from collections.abc import AsyncGenerator
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from fastapi import Depends, HTTPException
from sqlalchemy import and_, select
from sqlalchemy import delete as sql_delete
from sqlalchemy.exc import IntegrityError, SQLAlchemyError
from sqlalchemy.ext.asyncio import AsyncSession

from app.agent.models import DEFAULT_FAST_MODEL
from app.db.models import ProjectSession
from app.schema.codeRequest import AgentConfig, GenerateRequest
from app.utils.agent_skills import get_skills_manager
from app.utils.guard_contracts import get_guard_contracts
from app.utils.security import verify_token

from .project_config import (
    ALLOWED_PACKAGES,
    MAX_TEXT_FILE_SIZE,
    PROJECT_MIME_TYPES,
    PROJECTS_BASE_DIR,
    SKIP_DIRS,
)

logger = logging.getLogger(__name__)

_dependency_graph_cache: dict | None = None
_guard_contracts_cache: dict | None = None

_session_manager = None
_session_manager_lock = asyncio.Lock()
_approval_queues: dict[str, asyncio.Queue] = {}

_spec_cache = None
_spec_cache_lock = asyncio.Lock()

_feedback_learner = None
_feedback_learner_lock = asyncio.Lock()


def _normalize_project_path(project_path: str) -> Path:
    """把前端/历史客户端传来的项目路径归一化为绝对路径。

    兼容三种形式：绝对路径、``projects/1/x``（工作区相对）、``1/x``（projects 相对）。
    归一化本身不做范围判断，由调用方决定是否要求目录已存在。
    """
    base_dir = Path(PROJECTS_BASE_DIR).resolve()
    raw = (project_path or "").strip()
    if not raw:
        raise HTTPException(status_code=400, detail="项目路径不能为空")

    candidate = Path(raw)
    if candidate.is_absolute():
        return candidate.resolve()

    for prefix in ("./projects/", "projects/"):
        if raw.startswith(prefix):
            raw = raw[len(prefix):]
            break
    return (base_dir / raw).resolve()


def _validate_project_target(project_path: str, user_id: str) -> Path:
    """校验项目目标目录位于 PROJECTS_BASE_DIR 且归属当前用户。

    与 ``_validate_project_path`` 的区别是不要求目录已存在，供 ``/orchestrate``、
    ``/orchestrate/stream`` 等会新建目录的入口使用。
    """
    base_dir = Path(PROJECTS_BASE_DIR).resolve()
    project_dir = _normalize_project_path(project_path)
    if not project_dir.is_relative_to(base_dir) or project_dir == base_dir:
        logger.warning(f"路径越界 | 用户: {user_id} | 尝试访问: {project_dir}")
        raise HTTPException(status_code=403, detail="无权访问该路径")

    # 用户归属校验：允许三种布局——项目嵌套在 user_id 目录下、
    # 项目目录名末段为 user_id（{timestamp}_{unique_id}_{user_id}）、
    # 或压缩包上传目录 user_uploads/{user_id}/{name}。
    if user_id and user_id != "anonymous":
        relative_parts = project_dir.relative_to(base_dir).parts
        if not (
            (len(relative_parts) >= 2 and relative_parts[0] == user_id)
            or (
                len(relative_parts) >= 3
                and relative_parts[0] == "user_uploads"
                and relative_parts[1] == user_id
            )
            or project_dir.name.rsplit("_", 1)[-1] == user_id
        ):
            logger.warning(f"跨用户访问拒绝 | 请求用户: {user_id} | 项目目录: {project_dir.name}")
            raise HTTPException(
                status_code=403,
                detail="无权访问其他用户的项目；路径需为 用户ID/项目名，且只能访问自己的项目",
            )

    return project_dir


def _validate_project_path(project_path: str, user_id: str) -> Path:
    """校验已存在的项目目录：范围、归属、存在性与目录类型。"""
    project_dir = _validate_project_target(project_path, user_id)
    if not project_dir.exists():
        logger.warning(f"项目不存在 | 路径: {project_dir}")
        raise HTTPException(status_code=404, detail="项目不存在")
    if not project_dir.is_dir():
        logger.warning(f"不是文件夹 | 路径: {project_dir}")
        raise HTTPException(
            status_code=400,
            detail="不是有效的项目文件夹（需指向项目目录，而不是单个文件）",
        )
    return project_dir


def resolve_output_dir(output_dir: str) -> Path:
    """将 output_dir 转为绝对路径（兼容新旧格式）
    
    新格式: "{user_id}/{project_name}" (相对路径)
    旧格式: "./projects/orchestrator/project_*" (绝对路径)
    """
    if output_dir.startswith("./projects/"):
        # 旧格式：绝对路径
        return Path(output_dir).resolve()
    else:
        # 新格式：相对路径
        return (Path(PROJECTS_BASE_DIR) / output_dir).resolve()


MAX_IMPORT_FILES = 200
MAX_IMPORT_TOTAL_BYTES = 10 * 1024 * 1024
_IMPORT_SKIP_PARTS = set(SKIP_DIRS) | {"__MACOSX"}
_IMPORT_SKIP_NAMES = {".DS_Store", "Thumbs.db"}
_IMPORT_NAME_RE = re.compile(r"[^A-Za-z0-9._-]+")


def _sanitize_imported_relpath(raw: str) -> str | None:
    if not raw or not isinstance(raw, str):
        return None
    path = raw.replace("\\", "/").strip().lstrip("/")
    if not path or path.endswith(":"):
        return None
    parts = [part for part in path.split("/") if part and part != "."]
    if not parts:
        return None
    for part in parts:
        if part == ".." or part in _IMPORT_SKIP_PARTS or part in _IMPORT_SKIP_NAMES:
            return None
    return "/".join(parts)


def materialize_imported_project(
    user_id: str,
    files: list[dict[str, str]],
    project_name: str | None = None,
) -> dict[str, Any]:
    """Write imported text files under projects/{user_id}/{name}/ and return the relative path."""
    if not user_id or user_id == "anonymous":
        raise ValueError("无效的用户身份")
    if not files:
        raise ValueError("没有可导入的文件")
    if len(files) > MAX_IMPORT_FILES:
        raise ValueError(f"导入文件数超过上限（{MAX_IMPORT_FILES}）")

    stamp = datetime.now().strftime("%Y%m%d_%H%M%S_%f")[:-3]
    raw_name = (project_name or f"imported_{stamp}").strip()
    if raw_name.lower().endswith(".zip"):
        raw_name = raw_name[:-4]
    safe_name = _IMPORT_NAME_RE.sub("_", raw_name).strip("._-")[:80] or f"imported_{stamp}"
    relative_project = f"{user_id}/{safe_name}"
    dest = Path(PROJECTS_BASE_DIR) / relative_project
    if dest.exists():
        relative_project = f"{user_id}/{safe_name}_{stamp}"
        dest = Path(PROJECTS_BASE_DIR) / relative_project
    dest.mkdir(parents=True, exist_ok=True)
    dest_resolved = dest.resolve()

    written: list[str] = []
    total_bytes = 0
    for item in files:
        rel_path = _sanitize_imported_relpath((item or {}).get("path", ""))
        if not rel_path:
            continue
        content = (item or {}).get("content")
        if content is None:
            content = ""
        if not isinstance(content, str):
            continue
        encoded = content.encode("utf-8")
        if len(encoded) > MAX_TEXT_FILE_SIZE:
            raise ValueError(f"文件过大: {rel_path}")
        total_bytes += len(encoded)
        if total_bytes > MAX_IMPORT_TOTAL_BYTES:
            raise ValueError("导入内容超过大小上限")
        target = (dest / rel_path).resolve()
        if not target.is_relative_to(dest_resolved):
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
        written.append(rel_path)

    if not written:
        raise ValueError("没有可写入的有效文件")

    logger.info("导入项目已落地 | path=%s | files=%s", relative_project, len(written))
    return {
        "project_path": relative_project,
        "file_count": len(written),
        "files": written,
    }


def cleanup_session_files(output_dir: str) -> bool:
    """清理会话产生的文件
    
    Args:
        output_dir: 会话的 output_dir（相对路径或绝对路径）
    
    Returns:
        是否成功清理
    """
    try:
        full_path = resolve_output_dir(output_dir)
        if full_path.exists():
            shutil.rmtree(full_path)
            logger.info(f"已清理会话文件: {full_path}")
            return True
        return True  # 目录不存在也算成功
    except Exception as e:
        logger.error(f"清理会话文件失败: {output_dir} - {e}")
        return False


def _collect_files_sync(project_dir: Path) -> list[dict]:
    """同步扫描目录并收集文件元信息。

    该过程包含 `rglob`/`stat`/`open` 等阻塞文件系统调用，因此被放在线程池中
    执行，避免阻塞事件循环（见 `_collect_files`）。
    """
    entries: list[dict] = []
    try:
        for file_path in project_dir.rglob("*"):
            try:
                if any(part.startswith('.') or part in SKIP_DIRS for part in file_path.parts):
                    continue
                if not file_path.is_file():
                    continue
                rel_path = file_path.relative_to(project_dir)
                stat = file_path.stat()
                # rglob("*") 返回的每个文件名都会出现在 parts 中，隐藏名已被上方
                # 的 parts 检查跳过，这里的兜底分支结构上不可达。
                if file_path.name.startswith('.'):  # pragma: no cover - 上方 parts 检查已覆盖
                    continue
                suffix = file_path.suffix.lower()
                file_type = PROJECT_MIME_TYPES.get(suffix, 'text/plain')
                if stat.st_size > MAX_TEXT_FILE_SIZE:
                    continue
                try:
                    with open(file_path, 'r', encoding='utf-8') as f:
                        f.read(1024)
                except (UnicodeDecodeError, PermissionError, IOError):
                    continue
                # 文件列表也要带行数：历史会话恢复时前端只拿到元信息，
                # 缺少行数会让文件卡片显示「0 行」。按块统计，避免大文件全量读入。
                line_count = 0
                try:
                    with open(file_path, 'rb') as raw:
                        newlines = 0
                        for chunk in iter(lambda: raw.read(65536), b""):
                            newlines += chunk.count(b"\n")
                    line_count = newlines + 1 if stat.st_size > 0 else 0
                except OSError as exc:
                    logger.debug(f"统计行数失败 | 文件：{file_path} | 错误：{exc!s}")
                entries.append({
                    'name': file_path.name,
                    'path': str(rel_path),
                    'type': file_type,
                    'size': stat.st_size,
                    'line_count': line_count,
                    'modified': datetime.fromtimestamp(stat.st_mtime).isoformat()
                })
            except (ValueError, TypeError, RuntimeError, OSError) as e:
                logger.debug(f"读取文件失败 | 文件：{file_path} | 错误：{e!s}")
                continue
    except Exception as e:
        logger.error(f"扫描目录失败 | 目录：{project_dir} | 错误：{e!s}")
    return entries


async def _collect_files(project_dir: Path) -> AsyncGenerator[dict, None]:
    entries = await asyncio.to_thread(_collect_files_sync, project_dir)
    for entry in entries:
        yield entry


def _build_agent_config(req: GenerateRequest, stream: bool = False) -> AgentConfig:
    return AgentConfig(
        model=req.model,
        api_key_token=getattr(req, "api_key_token", None),
        provider_id=getattr(req, "provider_id", None),
        stream=stream,
        max_thinking_tokens=req.max_thinking_tokens,
        max_output_tokens=req.max_output_tokens,
        temperature=req.temperature,
        enable_validation=req.enable_validation,
        enable_venv_validation=req.enable_venv_validation,
        shared_base_venv="/opt/base_venv" if req.enable_venv_validation else None,
        auto_install_deps=False,
        allowed_packages=ALLOWED_PACKAGES
    )


def load_dependency_graph() -> dict | None:
    global _dependency_graph_cache
    if _dependency_graph_cache is not None:
        return _dependency_graph_cache
    graph_path = Path(__file__).parent.parent.parent.parent / "data" / "dependency_graph.json"
    if graph_path.exists():
        try:
            _dependency_graph_cache = json.loads(graph_path.read_text(encoding='utf-8'))
            logger.info(f"依赖图谱已加载: {_dependency_graph_cache.get('file_count', 0)} 个文件, "
                       f"{_dependency_graph_cache.get('edge_count', 0)} 条边")
            return _dependency_graph_cache
        except Exception as e:
            logger.error(f"依赖图谱加载失败: {e}")
    else:
        logger.warning("依赖图谱文件不存在，请先运行: python scripts/build_dependency_graph.py")
    return None


def load_guard_contracts() -> dict | None:
    global _guard_contracts_cache
    if _guard_contracts_cache is not None:
        return _guard_contracts_cache
    try:
        contracts = get_guard_contracts()
        _guard_contracts_cache = contracts.to_dict()
        logger.info(f"守护合约已加载: {len(contracts.rules)} 条规则")
        return _guard_contracts_cache
    except Exception as e:
        logger.error(f"守护合约加载失败: {e}")
    return None


def get_agent_knowledge_base() -> dict[str, Any]:
    return {
        "dependency_graph": load_dependency_graph(),
        "guard_contracts": load_guard_contracts(),
        "cognitive_skills": get_skills_manager().get_all_skills_context(),
    }


async def _safe_update_progress(update_progress, **kwargs) -> bool:
    for attempt in range(3):
        try:
            await update_progress(**kwargs)
            return True
        except Exception as e:
            logger.warning(f"进度更新失败 (尝试 {attempt+1}/3): {e}")
            if attempt < 2:
                await asyncio.sleep(0.1 * (attempt + 1))
    return False


def _create_zip_archive_safe(source_dir: Path, zip_path: Path):
    """按文件列表接口的过滤口径打包，避免把内部文件与构建残留交给用户。

    `shutil.make_archive` 原样打包整个目录，会把 `.dep_graph.json`、
    `__pycache__/*.pyc` 等平台内部产物混进用户下载包；这里与
    `_collect_files_sync` 保持一致：跳过点号开头的路径段与 `SKIP_DIRS`。
    """
    try:
        with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as archive:
            for file_path in source_dir.rglob("*"):
                rel_path = file_path.relative_to(source_dir)
                if any(part.startswith('.') or part in SKIP_DIRS for part in rel_path.parts):
                    continue
                if not file_path.is_file() or file_path.name.startswith('.'):
                    continue
                archive.write(file_path, rel_path.as_posix())
        logger.info(f"压缩完成 | 文件夹: {source_dir.name} -> {zip_path.name}")
        return True
    except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
        logger.error(f"压缩失败 | 文件夹: {source_dir} | 错误: {e!s}")
        return False


def _cleanup_temp_dir(temp_dir: str, project_name: str):
    try:
        if os.path.exists(temp_dir):
            shutil.rmtree(temp_dir, ignore_errors=True)
            logger.debug(f"清理完成 | 项目: {project_name} | 临时目录: {temp_dir}")
    except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
        logger.warning(f"清理失败 | 临时目录: {temp_dir} | 错误: {e!s}")


async def get_session_manager():
    global _session_manager
    if _session_manager is None:
        async with _session_manager_lock:
            # coverage.py 无法记录 async with 内最后一个 if 的 false 分支，这里
            # 是双重检查锁，false 路径由锁外调用直接返回覆盖。
            if _session_manager is None:  # pragma: no branch - async with 内 false 分支不可追踪
                from app.agent.session_manager import SessionManager
                from app.db.database import async_session
                _session_manager = SessionManager(db_session_factory=async_session)
    return _session_manager


async def get_spec_cache():
    global _spec_cache
    if _spec_cache is None:
        async with _spec_cache_lock:
            if _spec_cache is None:  # pragma: no branch - async with 内 false 分支不可追踪
                from app.agent.spec_cache import SpecCache
                _spec_cache = SpecCache()
    return _spec_cache


async def get_feedback_learner():
    global _feedback_learner
    if _feedback_learner is None:
        async with _feedback_learner_lock:
            if _feedback_learner is None:  # pragma: no branch - async with 内 false 分支不可追踪
                from app.agent.feedback_learner import FeedbackLearner
                _feedback_learner = FeedbackLearner()
    return _feedback_learner


async def _cleanup_old_session(user_id: str, db: AsyncSession):
    from app.core.config import settings

    max_sessions = settings.MAX_PROJECT_SESSIONS_PER_USER

    result = await db.execute(
        select(ProjectSession).where(
            ProjectSession.user_id == user_id,
            ProjectSession.status.in_(["running", "completed", "failed", "expired", "cancelled"])
        ).order_by(ProjectSession.created_at.desc())
    )
    all_sessions = result.scalars().all()

    if len(all_sessions) <= max_sessions:
        return

    sessions_to_keep = set(s.session_id for s in all_sessions[:max_sessions])
    sessions_to_cleanup = [s for s in all_sessions if s.session_id not in sessions_to_keep]

    for old_sess in sessions_to_cleanup:
        sm = await get_session_manager()
        session_file = sm._session_file(old_sess.session_id)
        # 会话文件与项目目录删除是阻塞 I/O，项目目录可能很大；移出事件循环执行。
        await asyncio.to_thread(_delete_session_files, session_file, old_sess.output_dir)

        from app.models.history import History
        await db.execute(
            sql_delete(History).where(
                History.user_id == user_id,
                History.metadata_json.contains(f'"session_id": "{old_sess.session_id}"')
            )
        )

        old_sess.status = "cancelled"
        old_sess.completed_at = datetime.now(timezone.utc)

    await db.commit()

    if sessions_to_cleanup:
        logger.info(f"已清理用户 {user_id} 的 {len(sessions_to_cleanup)} 个旧会话资源（保留最新 {max_sessions} 个）")


def _delete_session_files(session_file: Path, output_dir: str | None) -> None:
    """同步删除单个会话文件与项目目录，供 asyncio.to_thread 在工作线程调用。"""
    if session_file.exists():
        try:
            session_file.unlink()
            logger.info(f"已删除旧会话文件: {session_file}")
        except OSError as e:
            logger.warning(f"删除会话文件失败: {e}")

    if output_dir:
        output_path = Path(output_dir)
        if output_path.exists():
            try:
                shutil.rmtree(output_path)
                logger.info(f"已删除旧项目目录: {output_path}")
            except OSError as e:
                logger.warning(f"删除项目目录失败: {e}")


async def _detect_and_clean_zombie_sessions(db: AsyncSession, user_id: str) -> int:
    """
    检测并清理僵尸会话
    
    僵尸会话定义：
    1. DB 中 status=running 但内存中无对应 SessionState 的会话
    2. DB 中 status=running 且最后活动时间超过 7 天的会话
    
    Returns:
        清理的僵尸会话数量
    """
    from datetime import timedelta
    
    try:
        # 查询 DB 中 status=running 的会话
        result = await db.execute(
            select(ProjectSession).where(
                ProjectSession.user_id == int(user_id),
                ProjectSession.status == "running"
            )
        )
        running_sessions = result.scalars().all()
        
        if not running_sessions:
            return 0
        
        # 检查内存中是否有对应的 SessionState
        sm = await get_session_manager()
        zombie_count = 0
        
        # 7 天超时阈值（基于最后活动时间）
        timeout_threshold = datetime.now(timezone.utc) - timedelta(days=7)
        
        for session in running_sessions:
            is_zombie = False
            is_expired = False
            
            # 检查 1：最后活动时间超过 7 天
            last_activity_at = session.last_activity_at
            if last_activity_at and last_activity_at.tzinfo is None:
                last_activity_at = last_activity_at.replace(tzinfo=timezone.utc)
            if last_activity_at and last_activity_at < timeout_threshold:
                is_zombie = True
                is_expired = True
                logger.warning(f"检测到超时会话 (最后活动超过7天): session_id={session.session_id}, user_id={user_id}")
            
            # 检查 2：内存中无该会话
            if not is_zombie:
                memory_state = await sm._get_state(session.session_id)
                if memory_state is None:
                    is_zombie = True
                    logger.warning(f"检测到僵尸会话 (内存无状态): session_id={session.session_id}, user_id={user_id}")
            
            if is_zombie:
                # 仅过期会话回收磁盘；进程崩溃/重启留下的近期文件保留以支持继续生成。
                if is_expired and session.output_dir:
                    cleanup_session_files(session.output_dir)
                
                # 标记为 failed
                session.status = "failed"
                session.error_message = (
                    "会话超时自动清理"
                    if is_expired
                    else "僵尸会话自动清理（进程崩溃或重启，已生成文件保留）"
                )
                session.completed_at = datetime.now(timezone.utc)
                
                zombie_count += 1
        
        if zombie_count > 0:
            await db.commit()
            logger.info(f"已清理 {zombie_count} 个僵尸会话 (user_id={user_id})")
        
        return zombie_count
        
    except Exception as e:
        logger.exception(f"僵尸会话检测失败: {e}")
        return 0


async def _create_project_session(db: AsyncSession, user_id: int, session_id: str, requirement: str, output_dir: str):
    session = ProjectSession(
        session_id=session_id,
        user_id=user_id,
        requirement=requirement,
        output_dir=output_dir,
        status="running"
    )
    db.add(session)
    try:
        await db.commit()
    except IntegrityError as exc:
        # 每用户仅一行 running 的部分唯一索引兜底：跨 worker 并发创建时
        # 另一 worker 已抢先插入，回滚后转 409（进程内锁防不住这个窗口）
        await db.rollback()
        logger.warning(f"并发创建冲突：用户 {user_id} 已有 running 会话（session={session_id}）")
        raise HTTPException(status_code=409, detail="该用户已有运行中的生成任务，请稍后再试") from exc
    return session


async def _update_session_activity(db: AsyncSession, session_id: str):
    """更新会话的最后活动时间"""
    try:
        result = await db.execute(
            select(ProjectSession).where(ProjectSession.session_id == session_id)
        )
        session = result.scalar_one_or_none()
        if session:
            session.last_activity_at = datetime.now(timezone.utc)
            await db.commit()
    except Exception as e:
        logger.warning(f"更新会话活动时间失败: {session_id} - {e}")


async def _update_project_session_status(db: AsyncSession | None, session_id: str, status: str, files_generated: int = 0, files_total: int = 0, error_message: str | None = None):
    """更新会话状态（DB + 内存同步）"""
    if db is None:
        logger.warning(f"更新会话状态失败：db 为 None | session_id={session_id} | status={status}")
        return
    
    try:
        result = await db.execute(
            select(ProjectSession).where(ProjectSession.session_id == session_id)
        )
        session = result.scalar_one_or_none()
        if session:
            # 会话结束时清理文件（仅失败/取消时清理，成功完成时保留文件以支持 resume）
            if status in ("failed", "cancelled") and session.output_dir:
                cleanup_session_files(session.output_dir)
            
            session.status = status
            session.files_generated = files_generated
            session.files_total = files_total
            session.last_activity_at = datetime.now(timezone.utc)
            if error_message:
                session.error_message = error_message
            if status in ("completed", "failed", "cancelled"):
                session.completed_at = datetime.now(timezone.utc)
                session.lifecycle_status = "terminal"
                
                # 联动清理：同步更新内存中的会话状态
                try:
                    sm = await get_session_manager()
                    memory_state = await sm._get_state(session_id)
                    if memory_state:
                        memory_state.status = status
                        memory_state.completed_at = datetime.now(timezone.utc).isoformat()
                        memory_state.updated_at = datetime.now(timezone.utc).isoformat()
                        await sm._save_session(memory_state)
                        logger.debug(f"已同步内存会话状态: session_id={session_id} -> {status}")
                except Exception as e:
                    logger.warning(f"同步内存会话状态失败（不影响 DB 更新）: {e}")
            
            await db.commit()
        else:
            logger.warning(f"会话不存在：session_id={session_id}")
    except SQLAlchemyError as e:
        logger.exception(f"更新会话状态异常 | session_id={session_id} | error={e!s}")


def verify_admin_token(token: dict = Depends(verify_token)) -> dict:
    if token.get("role") not in ("admin", "superadmin"):
        raise HTTPException(status_code=403, detail="需要管理员权限")
    return token


async def verify_session_ownership(db: AsyncSession, session_id: str, user_id: str) -> ProjectSession:
    """
    验证会话所有权 - 防止越权操作
    
    Args:
        db: 数据库会话
        session_id: 会话 ID
        user_id: 用户 ID
        
    Returns:
        ProjectSession 对象
        
    Raises:
        HTTPException: 如果会话不存在或不属于当前用户
    """
    try:
        result = await db.execute(
            select(ProjectSession).where(
                and_(
                    ProjectSession.session_id == session_id,
                    ProjectSession.user_id == str(user_id)
                )
            )
        )
        session = result.scalar_one_or_none()
        
        if session is None:
            # 不区分"不存在"和"无权限"，防止信息泄露
            raise HTTPException(status_code=404, detail="会话不存在或无访问权限")
        
        return session
    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"验证会话所有权失败 | session_id={session_id} | error={e}")
        raise HTTPException(status_code=500, detail="验证会话失败") from e


# ==================== 意图检测 ====================

async def detect_resume_intent(
    requirement: str,
    model: str = DEFAULT_FAST_MODEL,
    api_key_token: str | None = None,
) -> dict[str, Any]:
    """
    检测用户输入是否包含"继续"意图
    
    Args:
        requirement: 用户输入
        model: 用于意图检测的轻量模型
        
    Returns:
        {
            "is_resume": bool,           # 是否是继续意图
            "has_changes": bool,         # 是否包含需求变更
            "additional_requirement": str,  # 补充的需求（如有）
            "original_requirement": str,    # 原始需求（从最近会话获取）
            "target_session_id": str,       # 目标会话 ID（空表示最近会话）
            "resume_type": str              # 恢复类型: "recent" | "historical"
        }
    """
    from app.utils import call_llm

    resume_keywords = [
        "继续", "继续生成", "继续项目", "继续开发", "继续写",
        "resume", "恢复项目", "接着生成", "接着写", "接着来",
        "上次",
    ]
    req_lower = requirement.lower()
    has_resume_keyword = any(
        (kw.lower() in req_lower) if kw.isascii() else (kw in requirement)
        for kw in resume_keywords
    )
    if not has_resume_keyword:
        return {
            "is_resume": False,
            "has_changes": False,
            "additional_requirement": "",
            "target_session_id": "",
            "resume_type": "recent",
        }

    prompt = f"""分析以下用户输入，判断是否包含"继续"意图。

用户输入："{requirement}"

请返回 JSON：
{{
  "is_resume": true/false,  // 是否是继续意图（继续、resume、恢复、接着来、修复上次的bug等）
  "has_changes": true/false,  // 是否包含需求变更或补充
  "additional_requirement": "补充的需求内容"  // 如果有补充需求，提取出来；否则为空字符串
}}

只返回 JSON，不要其他文字："""

    try:
        result = await call_llm(
            model=model,
            prompt=prompt,
            temperature=0.1,
            max_tokens=200,
            api_key_token=api_key_token,
        )
        
        content = result.get("choices", [{}])[0].get("message", {}).get("content", "")
        
        # 提取 JSON
        import json
        json_match = __import__('re').search(r'\{[^{}]+\}', content)
        if json_match:
            data = json.loads(json_match.group())
            return {
                "is_resume": data.get("is_resume", False),
                "has_changes": data.get("has_changes", False),
                "additional_requirement": data.get("additional_requirement", ""),
                "target_session_id": "",
                "resume_type": "recent"
            }
    except Exception as e:
        logger.warning(f"意图检测失败: {e}")
    
    # 兜底：简单关键词检测
    resume_keywords = ["继续", "继续生成", "继续项目", "继续开发", "resume", "恢复项目", "接着生成", "接着写"]
    is_resume = any(kw in requirement for kw in resume_keywords)
    
    return {
        "is_resume": is_resume,
        "has_changes": False,
        "additional_requirement": "",
        "target_session_id": "",
        "resume_type": "recent"
    }


async def resolve_resume_session(
    db: AsyncSession,
     user_id: str,
     requirement: str,
     model: str = DEFAULT_FAST_MODEL,
     limit: int = 20,
     api_key_token: str | None = None,
) -> ProjectSession | None:
    """
    方案 2：智能解析要恢复的 session
    
    根据用户输入，从最近 N 个 session 中找到最相关的那个。
    适用于"修复上上轮的登录 bug"等需要语义匹配的场景。
    
    Args:
        db: 数据库会话
        user_id: 用户 ID
        requirement: 用户输入
        model: 用于匹配的模型
        limit: 要检索的 session 数量
        
    Returns:
        最相关的 session，或者 None（没有找到可恢复的）
    """
    from app.utils import call_llm
    
    # 1. 获取用户最近的 session（排除 running 状态，因为那是当前正在进行的）
    query = select(ProjectSession).where(
        ProjectSession.user_id == user_id,
        ProjectSession.status.in_(["completed", "cancelled", "failed"])
    )
    query = query.order_by(ProjectSession.created_at.desc()).limit(limit)
    
    result = await db.execute(query)
    sessions = list(result.scalars().all())
    
    if not sessions:
        # 只检查 running 状态
        return await get_user_recent_session(db, user_id, status_filter="running")
    
    # 2. 构建 session 摘要列表
    session_summaries = []
    for i, s in enumerate(sessions):
        req_preview = s.requirement[:100] + ("..." if len(s.requirement) > 100 else "")
        session_summaries.append(
            f"[{i+1}] ID: {s.session_id}\n"
            f"    时间: {s.created_at.strftime('%Y-%m-%d %H:%M') if s.created_at else '未知'}\n"
            f"    需求: {req_preview}\n"
            f"    状态: {s.status}\n"
            f"    文件: {s.files_generated}/{s.files_total}"
        )
    
    summaries_text = "\n\n".join(session_summaries)
    
    # 3. 让 LLM 找到最相关的那个
    prompt = f"""你是会话匹配助手。根据用户的输入，从历史会话列表中找到最匹配的那个。

用户输入："{requirement}"

历史会话列表：
{summaries_text}

请返回最匹配的会话编号（数字 1-{len(sessions)}）。
如果没有任何匹配的，返回 0。
只返回数字，不要其他文字："""

    try:
        result = await call_llm(
            model=model,
            prompt=prompt,
            temperature=0.1,
            max_tokens=10,
            api_key_token=api_key_token,
        )
        
        content = result.get("choices", [{}])[0].get("message", {}).get("content", "").strip()
        import re
        match = re.search(r'\d+', content)
        if match:
            idx = int(match.group())
            if 1 <= idx <= len(sessions):
                return sessions[idx - 1]
    except Exception as e:
        logger.warning(f"智能匹配 session 失败: {e}")
    
    # 兜底：返回最近的
    return sessions[0] if sessions else None


async def analyze_files_to_regenerate(
     original_requirement: str,
     additional_requirement: str,
     generated_files: list[str],
     model: str = DEFAULT_FAST_MODEL,
     api_key_token: str | None = None,
) -> list[str]:
    """
    分析哪些文件需要重新生成
    
    Args:
        original_requirement: 原始需求
        additional_requirement: 补充/变更的需求
        generated_files: 已生成的文件列表
        model: 用于分析的模型
        
    Returns:
        需要重新生成的文件路径列表
    """
    from app.utils import call_llm
    
    files_str = "\n".join(f"- {f}" for f in generated_files)
    
    prompt = f"""分析需求变更，判断哪些文件需要重新生成。

原始需求：{original_requirement}

需求变更：{additional_requirement}

已生成的文件：
{files_str}

请分析需求变更会影响哪些文件，返回需要重新生成的文件列表。
只返回 JSON 数组，不要其他文字：
["file1.py", "file2.py"]"""

    try:
        result = await call_llm(
            model=model,
            prompt=prompt,
            temperature=0.1,
            max_tokens=500,
            api_key_token=api_key_token,
        )
        
        content = result.get("choices", [{}])[0].get("message", {}).get("content", "")
        
        # 提取 JSON 数组
        import json
        json_match = __import__('re').search(r'\[[^\[\]]*\]', content)
        if json_match:
            files_to_regenerate = json.loads(json_match.group())
            # 验证文件路径
            return [f for f in files_to_regenerate if f in generated_files]
    except Exception as e:
        logger.warning(f"文件分析失败: {e}")
    
    return []


async def get_user_recent_session(db: AsyncSession, user_id: str, status_filter: str | None = None) -> ProjectSession | None:
    """
    获取用户最近的会话
    
    Args:
        db: 数据库会话
        user_id: 用户 ID
        status_filter: 状态过滤（如 "running", "cancelled"）
    
    Returns:
        最近的会话或 None
    """
    try:
        query = select(ProjectSession).where(ProjectSession.user_id == user_id)
        
        if status_filter:
            query = query.where(ProjectSession.status == status_filter)
        
        query = query.order_by(ProjectSession.created_at.desc()).limit(1)
        
        result = await db.execute(query)
        return result.scalar_one_or_none()
    except Exception as e:
        logger.error(f"查询用户最近会话失败: {e}")
        return None
