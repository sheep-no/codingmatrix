"""统一的模型调用健康记账入口。

聊天 LLM 之外的嵌入、图像等模型原先不进入动态路由指标，管理面「模型健康」
因此长期显示未知。这里收口一个不改变主调用链路的 best-effort 记账函数。
"""

import logging

logger = logging.getLogger(__name__)


async def record_model_health(
    model: str,
    success: bool,
    latency_ms: float,
    error: str = "",
) -> None:
    """记录一次模型调用的健康指标；统计失败不得影响业务调用。"""
    try:
        from app.agent.dynamic_model_router import get_dynamic_router

        router = await get_dynamic_router()
        await router.record_call(
            model, success=success, latency_ms=latency_ms, error=error
        )
    except (RuntimeError, ValueError, KeyError, AttributeError, OSError) as exc:
        logger.debug("记录模型健康指标失败: %s", exc)
