# app/db/scheduler.py
import asyncio
import logging
import shutil
from datetime import datetime, timedelta
from pathlib import Path

from apscheduler.schedulers.asyncio import AsyncIOScheduler
from apscheduler.triggers.interval import IntervalTrigger
from sqlalchemy import select
from sqlalchemy.exc import SQLAlchemyError

from app.api.v1.ai_agent.project_config import PROJECTS_BASE_DIR
from app.core.config import settings
from app.core.time import utcnow_naive
from app.db.chat_archiver import ChatArchiver
from app.db.database import async_session
from app.models.file import File
from app.models.task import Task
from app.services.state_migration_service import (
    PROJECT_RETENTION_POLICIES,
    LocalProjectStorageAdapter,
    RetentionPolicy,
    process_retention_records,
    sweep_project_retention,
)
from app.services.worker_recovery_service import recover_expired_tasks
from app.utils.task_manager import task_manager

scheduler = AsyncIOScheduler()
logger = logging.getLogger(__name__)

UPLOAD_ROOT = Path("./uploads").resolve()

# LOG_CLEANUP_SCHEDULE 取值到清理间隔天数的映射（未知值回退每周）。
_LOG_CLEANUP_SCHEDULE_DAYS = {"daily": 1, "weekly": 7, "monthly": 30}


def _log_cleanup_interval_days() -> int:
    """将 settings.LOG_CLEANUP_SCHEDULE 解析为调度间隔天数。"""
    return _LOG_CLEANUP_SCHEDULE_DAYS.get(
        str(settings.LOG_CLEANUP_SCHEDULE).strip().lower(), 7
    )


def _deferred_start(seconds: int = 60) -> datetime:
    """返回长周期任务在进程启动后不久的首次触发时间。

    APScheduler 对未指定 ``start_date`` 的 ``IntervalTrigger`` 会把首次触发
    安排在 ``now + interval``。调度容器每次发版都会重建，重启周期远短于
    7/10 天，文件清理、归档等长周期任务因此几乎永不执行。给出临近的
    ``start_date`` 让首次触发落在启动后不久，后续仍按原间隔重复。
    """
    return datetime.now() + timedelta(seconds=seconds)


def _delete_managed_path(raw_path: str) -> bool:
    """删除受管上传目录内的文件或目录。

    只允许删除 ``UPLOAD_ROOT`` 下的路径，避免 DB 脏数据或误配置把
    ``shutil.rmtree`` 指向目录树外部。返回 True 表示磁盘上已无该产物，
    调用方可安全清理数据库记录；返回 False 表示删除未完成，应保留记录
    以便下个周期重试。
    """
    if not raw_path:
        return False
    try:
        target = Path(raw_path).resolve()
    except (OSError, RuntimeError, ValueError):
        logger.warning("文件路径无法解析，跳过删除 | path=%s", raw_path)
        return False
    if target == UPLOAD_ROOT or not target.is_relative_to(UPLOAD_ROOT):
        logger.warning("文件路径不在上传目录内，跳过删除 | path=%s", raw_path)
        return False
    try:
        if target.is_dir():
            shutil.rmtree(target)
        else:
            target.unlink()
        return True
    except FileNotFoundError:
        # 目标已不存在等价于删除完成，避免 exists→remove 的 TOCTOU 误判
        return True
    except OSError as exc:
        logger.error("删除物理文件失败 | path=%s | error=%s", raw_path, exc)
        return False


async def archive_task():
    """定时归档任务：每 10 天执行一次"""
    async with async_session() as db:
        archiver = ChatArchiver(db)
        await archiver.archive_all_users()


async def cleanup_files_task():
    """
    定时清理文件任务：每 7 天执行一次
    - 清理软删除超过 7 天的文件
    - 清理上传超过 30 天且无关联任务的孤立文件
    """
    async with async_session() as db:
        deleted_count = 0
        orphaned_count = 0
        
        try:
            # 1. 清理软删除超过 7 天的文件
            all_deleted = (await db.execute(
                select(File).where(File.is_deleted == 1)
            )).scalars().all()
            
            for file in all_deleted:
                # 检查是否超过 7 天
                if file.updated_at:
                    days_since_deleted = (utcnow_naive() - file.updated_at).days
                    if days_since_deleted > 7:
                        # 仅当物理文件确认删除后才移除数据库记录；否则保留记录
                        # 以便下个周期重试，避免磁盘残留永久失去索引。
                        if await asyncio.to_thread(_delete_managed_path, file.file_path):
                            logger.info(f"删除物理文件：{file.file_path}")
                            await db.delete(file)
                            deleted_count += 1
                        else:
                            logger.warning(
                                f"物理文件未删除，保留记录以便重试 | file_id={file.id}"
                            )
            
            # 2. 清理上传超过 30 天且无关联任务的孤立文件
            orphaned_cutoff = utcnow_naive() - timedelta(days=30)
            
            orphaned_files = (await db.execute(
                select(File)
                .where(File.created_at < orphaned_cutoff)
                .where(File.is_deleted == 0)
            )).scalars().all()

            # 一次查询取回全部关联关系，替代逐文件 N+1 查询
            orphaned_ids = [file.id for file in orphaned_files]
            linked_ids: set = set()
            if orphaned_ids:
                linked_rows = (await db.execute(
                    select(Task.input_file_id).where(Task.input_file_id.in_(orphaned_ids))
                )).all()
                linked_ids = {row[0] for row in linked_rows if row[0] is not None}

            for file in orphaned_files:
                if file.id not in linked_ids:
                    # 仅当物理文件确认删除后才移除数据库记录
                    if await asyncio.to_thread(_delete_managed_path, file.file_path):
                        logger.info(f"删除孤立文件：{file.file_path}")
                        await db.delete(file)
                        orphaned_count += 1
                    else:
                        logger.warning(
                            f"孤立文件未删除，保留记录以便重试 | file_id={file.id}"
                        )
            
            await db.commit()
            
            logger.info(
                f"文件清理完成 | 删除过期文件={deleted_count} | 删除孤立文件={orphaned_count}"
            )
            
        except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
            await db.rollback()
            logger.error(f"文件清理任务失败：{str(e)}", exc_info=True)
            raise


async def cleanup_tasks_task():
    """
    定时清理任务队列：每 7 天执行一次
    - 清理数据库中 7 天前的已完成/失败/取消任务
    - 清理内存中的旧任务记录
    """
    async with async_session() as db:
        deleted_count = 0
        
        try:
            # 1. 清理数据库中 7 天前的任务
            cutoff = utcnow_naive() - timedelta(days=7)
            
            old_tasks = (await db.execute(
                select(Task).where(
                    Task.created_at < cutoff,
                    Task.status.in_(["success", "failed", "timeout", "cancelled"])
                )
            )).scalars().all()
            
            for task in old_tasks:
                await db.delete(task)
                deleted_count += 1
            
            await db.commit()
            
            # 2. 清理内存中的旧任务
            memory_count = await task_manager.cleanup_old_tasks(days=7)
            
            logger.info(
                f"任务清理完成 | 数据库清理={deleted_count} | 内存清理={memory_count}"
            )
            
        except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
            await db.rollback()
            logger.error(f"任务清理任务失败：{str(e)}", exc_info=True)
            raise


async def cleanup_logs_task():
    """
    定时清理日志文件：每 7 天执行一次
    - 删除超过保留期的日志文件
    - 压缩旧日志文件节省空间
    """
    try:
        from app.utils.log_archiver import get_log_archiver
        archiver = get_log_archiver()
        stats = archiver.archive_all()
        logger.info(
            f"日志归档完成 | 轮转={len(stats['rotated'])} | 归档={len(stats['archived'])} | 清理={len(stats['cleaned'])}"
        )
    except Exception as e:
        logger.error(f"日志清理任务失败：{str(e)}", exc_info=True)


async def recover_expired_tasks_task():
    """每分钟扫描过期 worker lease 并重新投递可重试任务。"""
    async with async_session() as db:
        try:
            recovered = await recover_expired_tasks(db, limit=100)
            await db.commit()
            if recovered:
                logger.info(f"过期任务恢复完成 | count={len(recovered)} | task_ids={recovered}")
        except Exception as e:
            await db.rollback()
            logger.error(f"过期任务恢复失败：{str(e)}", exc_info=True)


async def unified_retention_task():
    """按统一状态策略推进归档和外部产物清理。"""
    async with async_session() as db:
        try:
            policies = [
                RetentionPolicy(
                    name="default",
                    archive_after_seconds=7 * 24 * 60 * 60,
                    cleanup_after_seconds=30 * 24 * 60 * 60,
                ),
                *PROJECT_RETENTION_POLICIES.values(),
            ]
            result = {}
            for policy in policies:
                current = await process_retention_records(
                    db,
                    policy,
                    project_storage=LocalProjectStorageAdapter(Path(PROJECTS_BASE_DIR)),
                )
                for key, value in current.items():
                    result[key] = result.get(key, 0) + value
            await db.commit()
            logger.info("统一状态保留任务完成 | result=%s", result)
        except Exception as e:
            await db.rollback()
            logger.error(f"统一状态保留任务失败：{str(e)}", exc_info=True)


async def project_retention_sweep_task():
    """每日扫描项目活动时间并创建幂等保留记录。"""
    async with async_session() as db:
        try:
            result = await sweep_project_retention(db)
            await db.commit()
            logger.info("项目保留扫描完成 | result=%s", result)
        except Exception as e:
            await db.rollback()
            logger.error(f"项目保留扫描失败：{str(e)}", exc_info=True)


async def cleanup_generated_assets_task():
    """每天清理超过保留期的 PPT 与 Kolors 生成物。"""
    try:
        from app.services.generated_asset_retention import cleanup_generated_assets

        result = await cleanup_generated_assets()
        logger.info("生成物保留清理完成 | result=%s", result)
    except Exception as e:
        logger.error(f"生成物保留清理失败：{str(e)}", exc_info=True)


# 配置定时任务
# 1. 对话归档 - 每 10 天执行一次
scheduler.add_job(
    archive_task,
    trigger=IntervalTrigger(days=10, start_date=_deferred_start()),
    id="chat_archive",
    replace_existing=True,
    max_instances=1,
    coalesce=True,
)

# 2. 文件清理 - 每 7 天执行一次
scheduler.add_job(
    cleanup_files_task,
    trigger=IntervalTrigger(days=7, start_date=_deferred_start()),
    id="file_cleanup",
    replace_existing=True,
    max_instances=1,
    coalesce=True,
)

# 3. 任务清理 - 每 7 天执行一次
scheduler.add_job(
    cleanup_tasks_task,
    trigger=IntervalTrigger(days=7, start_date=_deferred_start()),
    id="task_cleanup",
    replace_existing=True,
    max_instances=1,
    coalesce=True,
)

# 4. 日志清理 - 周期由 LOG_CLEANUP_SCHEDULE 决定（daily/weekly/monthly）
scheduler.add_job(
    cleanup_logs_task,
    trigger=IntervalTrigger(days=_log_cleanup_interval_days(), start_date=_deferred_start()),
    id="log_cleanup",
    replace_existing=True,
    max_instances=1,
    coalesce=True,
)

# 5. 项目保留扫描 - 每天执行一次
scheduler.add_job(
    project_retention_sweep_task,
    trigger=IntervalTrigger(days=1, start_date=_deferred_start()),
    id="project_retention_sweep",
    replace_existing=True,
    max_instances=1,
    coalesce=True,
)

# 5. worker lease 恢复 - 每分钟执行一次
scheduler.add_job(
    recover_expired_tasks_task,
    trigger=IntervalTrigger(minutes=1),
    id="worker_lease_recovery",
    replace_existing=True,
    max_instances=1,
    coalesce=True,
)

# 6. 统一状态归档与外部产物清理 - 每天执行一次
scheduler.add_job(
    unified_retention_task,
    trigger=IntervalTrigger(days=1, start_date=_deferred_start()),
    id="unified_state_retention",
    replace_existing=True,
    max_instances=1,
    coalesce=True,
)


# 7. PPT / Kolors 生成物按龄淘汰 - 每天执行一次
scheduler.add_job(
    cleanup_generated_assets_task,
    trigger=IntervalTrigger(days=1, start_date=_deferred_start()),
    id="generated_asset_retention",
    replace_existing=True,
    max_instances=1,
    coalesce=True,
)


def start_scheduler():
    """启动定时任务调度器"""
    scheduler.start()
    logger.info("定时任务调度器已启动")
    logger.info("  - 对话归档：每 10 天执行")
    logger.info("  - 文件清理：每 7 天执行")
    logger.info("  - 任务清理：每 7 天执行")
    logger.info("  - 日志清理：每 7 天执行")
    logger.info("  - 项目保留扫描：每 1 天执行")
    logger.info("  - worker lease 恢复：每 1 分钟执行")
    logger.info("  - 统一状态保留：每 1 天执行")
    logger.info("  - 生成物保留清理：每 1 天执行")


def stop_scheduler() -> None:
    """停止当前进程的 scheduler，供应用生命周期和独立服务调用。"""
    if scheduler.running:
        scheduler.shutdown(wait=False)
        logger.info("定时任务调度器已停止")
