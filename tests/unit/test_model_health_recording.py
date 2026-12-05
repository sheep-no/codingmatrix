"""统一模型健康记账入口测试。"""

from unittest.mock import AsyncMock

import pytest

from app.utils import model_health


@pytest.mark.asyncio
async def test_record_model_health_forwards_to_router(monkeypatch):
    recorded = []

    class _Router:
        async def record_call(self, model, success, latency_ms, error=""):
            recorded.append((model, success, latency_ms, error))

    async def _get_router():
        return _Router()

    monkeypatch.setattr(
        "app.agent.dynamic_model_router.get_dynamic_router", _get_router
    )

    await model_health.record_model_health("BAAI/bge-m3", True, 12.5)

    assert recorded == [("BAAI/bge-m3", True, 12.5, "")]


@pytest.mark.asyncio
async def test_record_model_health_swallows_router_errors(monkeypatch):
    monkeypatch.setattr(
        "app.agent.dynamic_model_router.get_dynamic_router",
        AsyncMock(side_effect=RuntimeError("metrics down")),
    )

    # 统计失败不得影响业务调用
    await model_health.record_model_health("image-model", False, 1.0, "boom")
