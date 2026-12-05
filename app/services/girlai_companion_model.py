"""Model selection metadata for GirlAI companion workloads."""

from dataclasses import asdict
from typing import Any

from app.agent.dynamic_model_router import DynamicModelRouter, get_dynamic_router
from app.agent.models import DEFAULT_FAST_MODEL


class CompanionModelService:
    """Select configured models for companion task roles."""

    async def select_models(self) -> dict[str, Any]:
        router: DynamicModelRouter = await get_dynamic_router()
        assignment = router.get_assignment()
        return {
            "conversation": assignment.reviewer_model,
            # 情绪/意图分类只需稳定 JSON，使用快速模型避免推理模型拖慢每个回合。
            "classification": DEFAULT_FAST_MODEL,
            "memory": DEFAULT_FAST_MODEL,
            "fallback": assignment.fallback_model,
            "assignment": asdict(assignment),
        }


__all__ = ["CompanionModelService"]
