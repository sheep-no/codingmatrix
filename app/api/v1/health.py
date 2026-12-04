"""
健康检查 API

用于 K8s/Docker 健康检查和监控系统

端点：
- GET /api/v1/health - 基础健康检查
- GET /api/v1/health/ready - 就绪检查 (数据库连接、Redis 连接)
- GET /api/v1/health/live - 存活检查 (简单返回 200)
- GET /api/v1/health/detailed - 详细健康信息
- GET /api/v1/health/metrics - Prometheus 指标
- GET /api/v1/health/models - 模型健康状态
"""
import logging
import os
from datetime import datetime, timezone

from fastapi import APIRouter, BackgroundTasks, Depends, Response
from pydantic import BaseModel, Field

from app.core.config import settings
from app.core.version import APP_VERSION
from app.services.alert_notifier import notify_alerts
from app.services.health_checker import health_checker
from app.services.prometheus_metrics import generate_metrics_text
from app.utils.security import verify_metrics_access, verify_token

logger = logging.getLogger(__name__)
router = APIRouter(prefix="/health", tags=["健康检查"])


class AlertmanagerAlert(BaseModel):
    status: str = "firing"
    labels: dict[str, str] = Field(default_factory=dict)
    annotations: dict[str, str] = Field(default_factory=dict)
    startsAt: str | None = None
    endsAt: str | None = None


class AlertmanagerWebhook(BaseModel):
    version: str = "4"
    status: str = "firing"
    alerts: list[AlertmanagerAlert] = Field(default_factory=list, max_length=100)


def _release_info() -> dict:
    """返回部署版本与提交号，供线上核对实际运行产物。"""
    return {
        "version": APP_VERSION,
        "commit": (settings.GIT_COMMIT or "unknown").strip() or "unknown",
    }


def _read_meminfo() -> dict:
    """读取 Linux 内存水位；不可用时返回空字典。"""
    values: dict[str, int] = {}
    try:
        with open("/proc/meminfo", "r", encoding="ascii") as meminfo:
            for line in meminfo:
                key, _, rest = line.partition(":")
                parts = rest.split()
                if parts and parts[0].isdigit():
                    values[key] = int(parts[0]) * 1024
    except OSError:
        return {}
    total = values.get("MemTotal", 0)
    available = values.get("MemAvailable")
    if available is None:
        available = (
            values.get("MemFree", 0)
            + values.get("Buffers", 0)
            + values.get("Cached", 0)
        )
    if total <= 0:
        return {}
    return {"total": total, "available": max(available, 0)}


def _memory_status(meminfo: dict | None = None) -> dict | None:
    """把内存水位转换为 health 响应中的可告警状态。"""
    snapshot = meminfo if meminfo is not None else _read_meminfo()
    if not snapshot:
        return None
    total = snapshot.get("total", 0)
    available = snapshot.get("available", 0)
    if total <= 0:
        return None
    used = max(total - available, 0)
    percent = round(used / total * 100, 1)
    if percent >= settings.MEMORY_CRITICAL_PERCENT:
        status = "critical"
    elif percent >= settings.MEMORY_ALERT_PERCENT:
        status = "warning"
    else:
        status = "ok"
    return {
        "status": status,
        "percent": percent,
        "total_bytes": total,
        "used_bytes": used,
        "available_bytes": available,
        "available_megabytes": available // 1024 // 1024,
        "alert_percent": settings.MEMORY_ALERT_PERCENT,
        "critical_percent": settings.MEMORY_CRITICAL_PERCENT,
    }


@router.get("", summary="基础健康检查")
async def health_check():
    """
    基础健康检查

    返回:
    - status: healthy/degraded/unhealthy
    - timestamp: 检查时间
    - version: 应用版本
    """
    try:
        db_ok = await _check_db_quick()
        redis_ok = await _check_redis_quick()

        status = "healthy" if (db_ok and redis_ok) else "unhealthy"

        memory = _memory_status()
        warnings = []
        if memory and memory["status"] != "ok":
            if status == "healthy":
                status = "degraded"
            warnings.append(
                f"内存使用率 {memory['percent']}%，"
                f"可用 {memory['available_megabytes']} MB，"
                f"阈值 {memory['alert_percent']}% / {memory['critical_percent']}%"
            )
        payload = {
            "status": status,
            "timestamp": datetime.now(timezone.utc).isoformat(),
            **_release_info(),
            "warnings": warnings,
        }
        if memory:
            payload["memory"] = memory
        return payload
    except Exception as e:
        logger.error(f"健康检查异常: {e}")
        return {
            "status": "unhealthy",
            "timestamp": datetime.now(timezone.utc).isoformat(),
            **_release_info(),
        }


@router.get("/ready", summary="就绪检查")
async def readiness_check():
    """
    就绪检查

    检查数据库连接和 Redis 连接
    用于 K8s readiness probe
    """
    checks = {}
    all_ready = True

    db_result = await _check_db_quick()
    checks["database"] = {"status": "connected" if db_result else "disconnected"}
    if not db_result:
        all_ready = False

    redis_result = await _check_redis_quick()
    checks["redis"] = {"status": "connected" if redis_result else "disconnected"}
    if not redis_result:
        all_ready = False

    return {
        "status": "ready" if all_ready else "not_ready",
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "checks": checks,
    }


@router.get("/live", summary="存活检查")
async def liveness_check():
    """
    存活检查

    简单返回 200，用于 K8s liveness probe
    """
    return {
        "status": "alive",
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }


async def _check_db_quick() -> bool:
    """快速数据库连接检查"""
    try:
        from sqlalchemy import text

        from app.db.database import async_session
        async with async_session() as db:
            await db.execute(text("SELECT 1"))
        return True
    except Exception as e:
        logger.error(f"数据库连接检查失败: {e}")
        return False


async def _check_redis_quick() -> bool:
    """快速 Redis 连接检查"""
    try:
        redis_url = os.getenv("REDIS_URL")
        if not redis_url:
            return True

        from app.utils.cache import get_cache
        cache = await get_cache(redis_url)
        await cache.set("_health_check", "ok", ttl=5)
        value = await cache.get("_health_check")
        return value == "ok"
    except Exception as e:
        logger.error(f"Redis 连接检查失败: {e}")
        return False


@router.get("/detailed", summary="详细健康信息")
async def detailed_health_check(token: dict = Depends(verify_token)):
    """
    详细健康信息（需要认证）

    返回完整的健康检查报告，包含所有组件的详细信息
    """
    return await health_checker.check_all()


@router.get("/metrics", include_in_schema=False)
async def prometheus_metrics(token: dict = Depends(verify_metrics_access)):
    """
    Prometheus 指标端点

    供外部 Prometheus 服务器定时抓取
    格式：Prometheus text exposition format
    """
    import gc

    import psutil

    from app.services.prometheus_metrics import prometheus_metrics

    prometheus_metrics.set_memory_usage(psutil.virtual_memory().used)
    prometheus_metrics.set_health_status("api", True)

    try:
        from app.services.websocket_manager import get_ws_manager
        ws_manager = get_ws_manager()
        count = ws_manager.get_connection_count()
        prometheus_metrics.set_websocket_connections(count)
        prometheus_metrics.set_health_status("websocket", True)
    except Exception:
        prometheus_metrics.set_health_status("websocket", False)

    gc_stats = gc.get_stats()
    if gc_stats:
        prometheus_metrics._registry.counter("python_gc_objects_collected", {"generation": "all"})

    text = generate_metrics_text()
    return Response(content=text, media_type="text/plain; charset=utf-8")


@router.post("/alerts", include_in_schema=False)
async def receive_alertmanager_webhook(
    payload: AlertmanagerWebhook,
    background_tasks: BackgroundTasks,
    _token: dict = Depends(verify_metrics_access),
) -> dict:
    """Receive Alertmanager notifications and surface them in structured logs."""
    for alert in payload.alerts:
        labels = alert.labels
        summary = (
            alert.annotations.get("summary")
            or alert.annotations.get("description")
            or ""
        )[:200]
        logger.warning(
            "alertmanager_alert status=%s alertname=%s severity=%s provider=%s model=%s summary=%s",
            alert.status,
            labels.get("alertname", "unknown"),
            labels.get("severity", "unknown"),
            labels.get("provider", "unknown"),
            labels.get("model", "unknown"),
            summary,
        )
    background_tasks.add_task(
        notify_alerts, [alert.model_dump() for alert in payload.alerts]
    )
    return {"received": len(payload.alerts), "status": payload.status}


@router.get("/models", summary="模型健康状态")
async def model_health_check():
    """
    模型健康状态

    返回所有模型的健康指标：
    - 健康分数
    - 成功率
    - 平均延迟
    - P95 延迟
    - 队列深度
    - 状态 (healthy/degraded/circuit_breaker)
    """
    from app.agent.dynamic_model_router import get_dynamic_router

    router_instance = await get_dynamic_router()
    health_report = await router_instance.get_model_health_report()

    return {
        "status": "success",
        "models": health_report,
        "timestamp": datetime.now(timezone.utc).isoformat()
    }
