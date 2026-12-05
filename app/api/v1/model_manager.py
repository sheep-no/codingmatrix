"""
模型浏览接口（用户端）

功能：
1. 查看所有可用模型
2. 获取当前默认模型
3. 按能力筛选模型
4. 查看 Agent 模型配置（只读）
"""

import asyncio
import logging
from typing import Any, Dict, List, Optional

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel

from app.utils.aicloud.model_registry import MODEL_REGISTRY, ModelCapability, get_default_model, get_model
from app.utils.security import require_superadmin, verify_token

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/models", tags=["模型浏览"])


# ==================== 响应模型 ====================

class ModelInfoResponse(BaseModel):
    id: str
    name: str
    model_key: str
    description: str
    model_type: str = "chat"
    capabilities: List[str]
    tags: List[str]
    is_default: bool = False
    is_free: bool = False
    max_context: int = 0
    max_tokens: int = 0
    cost_per_1m_input: float = 0.0
    cost_per_1m_output: float = 0.0


class ModelListResponse(BaseModel):
    models: List[ModelInfoResponse]
    total: int
    default_model: str


class AgentModelConfigResponse(BaseModel):
    version: str
    description: str
    last_updated: str
    roles: Dict[str, str] = {}
    fallback_chain: Optional[List[str]] = None
    error_type_models: Optional[Dict[str, str]] = None
    settings: Optional[Dict[str, Any]] = None
    global_thinking_ratio: float = 0.5
    models: Dict[str, Dict[str, Any]] = {}


class UpdateAgentModelConfigRequest(BaseModel):
    role: str
    model_id: str
    complexity: str = "MEDIUM"


# ==================== 全局状态 ====================

_runtime_default_model: Optional[str] = None


def get_current_default_model_id() -> str:
    """获取当前默认模型 ID"""
    if _runtime_default_model:
        return _runtime_default_model
    configured = _configured_default_model_id()
    if configured:
        return configured
    return get_default_model().id


def _configured_default_model_id() -> Optional[str]:
    """读取持久化的聊天默认模型；缺失或已下线时回落到注册表默认值。"""
    try:
        from app.services.model_config_manager import get_model_config_manager

        model_id = get_model_config_manager().get_defaults().get("chat")
    except (RuntimeError, ValueError, KeyError, AttributeError, OSError):
        return None
    if model_id and model_id in MODEL_REGISTRY:
        return model_id
    return None


def _model_type(model_id: str) -> str:
    """从统一模型配置区分对话/嵌入/图像等类型，注册表本身不带类型。"""
    try:
        from app.services.model_config_manager import get_model_config_manager

        configured = get_model_config_manager().get_model(model_id)
        if configured is not None:
            return configured.model_type
    except (RuntimeError, ValueError, KeyError, AttributeError, OSError):
        pass
    return "chat"


def _build_model_response(model_id: str, model, is_default: bool) -> ModelInfoResponse:
    """由注册表条目构建响应，缺失的可选字段按免费零成本兜底。"""
    return ModelInfoResponse(
        id=model_id,
        name=model.name,
        model_key=model.model_key,
        description=model.description,
        model_type=_model_type(model_id),
        capabilities=[c.value for c in model.capabilities],
        tags=model.tags,
        is_default=is_default,
        is_free=getattr(model, "is_free", True),
        max_context=getattr(model, "max_context", 0),
        max_tokens=getattr(model, "max_tokens", 0),
        cost_per_1m_input=getattr(model, "cost_per_1m_input", 0.0),
        cost_per_1m_output=getattr(model, "cost_per_1m_output", 0.0),
    )


# ==================== API 端点 ====================

# 同时注册无斜杠别名，避免 SPA catch-all 先匹配到 /api/v1/models 后返回 404。
@router.get("", response_model=ModelListResponse, include_in_schema=False)
@router.get("/", response_model=ModelListResponse, summary="获取所有可用模型")
async def list_models(
    capability: Optional[str] = None,
    free_only: bool = False
):
    """获取所有可用模型，并按能力和免费标记筛选。"""
    models = []
    for model_id, model in MODEL_REGISTRY.items():
        if free_only and not model.is_free:
            continue
        if capability:
            try:
                cap = ModelCapability(capability)
                if cap not in model.capabilities:
                    continue
            except ValueError:
                raise HTTPException(status_code=400, detail=f"无效的能力类型：{capability}")

        is_default = model_id == get_current_default_model_id()
        models.append(_build_model_response(model_id, model, is_default))

    return ModelListResponse(
        models=models,
        total=len(models),
        default_model=get_current_default_model_id()
    )


@router.get("/default", response_model=ModelInfoResponse, summary="获取当前默认模型")
async def get_default():
    """获取当前默认模型的详细信息"""
    model_id = get_current_default_model_id()
    model = get_model(model_id)
    if not model:
        raise HTTPException(status_code=404, detail=f"模型 {model_id} 不存在")
    return _build_model_response(model_id, model, True)


@router.get("/capabilities/list", summary="列出所有可用能力")
async def list_capabilities():
    """列出所有可用的模型能力类型"""
    return {
        "capabilities": [cap.value for cap in ModelCapability],
        "description": {
            "text": "文本生成与对话",
            "code": "代码生成与理解",
            "vision": "视觉理解与图像分析",
            "reasoning": "逻辑推理",
            "fast": "轻量快速响应"
        }
    }


@router.get("/agent-config", response_model=AgentModelConfigResponse, summary="获取 Agent 模型配置")
async def get_agent_model_config(token: dict = Depends(verify_token)):
    """获取当前 Agent 各环节使用的模型配置（只读）"""
    from app.agent.dynamic_model_router import (
        MODEL_KEY_TO_ID,
        _load_roles_assignment,
        load_agent_model_config,
    )

    config = load_agent_model_config()
    if not config:
        assignment = _load_roles_assignment()
        roles = {
            "architect": MODEL_KEY_TO_ID.get(assignment.architect_model, assignment.architect_model),
            "frontend": MODEL_KEY_TO_ID.get(assignment.frontend_model, assignment.frontend_model),
            "backend": MODEL_KEY_TO_ID.get(assignment.backend_model, assignment.backend_model),
            "reviewer": MODEL_KEY_TO_ID.get(assignment.reviewer_model, assignment.reviewer_model),
            "fallback": MODEL_KEY_TO_ID.get(assignment.fallback_model, assignment.fallback_model),
        }
        return AgentModelConfigResponse(
            version="3.1",
            description="Agent 模型配置 - 按角色分配模型",
            last_updated="未配置",
            roles=roles,
            fallback_chain=[],
            error_type_models={},
            settings={},
            global_thinking_ratio=0.5,
            models={}
        )
    roles = config.get("roles", {})
    # 兼容 v2.0 格式：从 assignments 中提取
    if not roles and "assignments" in config:
        medium = config["assignments"].get("MEDIUM") or config["assignments"].get("LARGE") or {}
        roles = {k.removesuffix("_model"): v for k, v in medium.items() if k.endswith("_model")}
    return AgentModelConfigResponse(
        version=config.get("version", "3.1"),
        description=config.get("description", ""),
        last_updated=config.get("last_updated", ""),
        roles=roles,
        fallback_chain=config.get("fallback_chain") or config.get("fallback_chains", {}).get("default"),
        error_type_models=config.get("error_type_models"),
        settings=config.get("settings"),
        global_thinking_ratio=config.get("global_thinking_ratio", 0.5),
        models=config.get("models", {})
    )


@router.put("/agent-config", summary="更新 Agent 角色模型")
async def update_agent_model_config(
    request: UpdateAgentModelConfigRequest,
    current_user: dict = Depends(require_superadmin),
):
    """更新 Agent 角色模型（仅超级管理员）。

    v1 原本只有只读的 GET。若无 PUT，把「角色使用的模型」保存到这一路径
    的调用方会收到 404；这里作为 v2 写接口的别名，委托统一配置管理器落盘，
    并复用同一套校验与运行时刷新，避免两套写入口行为漂移。
    """
    from app.services.model_config_manager import get_model_config_manager

    valid_roles = {"architect", "frontend", "backend", "reviewer", "fallback"}
    if request.role not in valid_roles:
        raise HTTPException(
            status_code=400,
            detail=f"无效的角色: {request.role}，可用: {', '.join(sorted(valid_roles))}",
        )

    manager = get_model_config_manager()
    if manager.get_model(request.model_id) is None:
        raise HTTPException(status_code=404, detail=f"模型 {request.model_id} 不存在")

    if not await asyncio.to_thread(manager.update_agent_role, request.role, request.model_id):
        raise HTTPException(status_code=500, detail="保存 Agent 模型配置失败")

    logger.info(
        f"更新角色模型 | 操作用户={current_user.get('sub')} | "
        f"{request.role} -> {request.model_id}"
    )
    from app.agent.dynamic_model_router import load_agent_model_config

    config = await asyncio.to_thread(load_agent_model_config)
    return {
        "success": True,
        "message": f"已更新 {request.role} 为 {request.model_id}",
        "config": config or {},
    }


@router.get("/{model_id}", response_model=ModelInfoResponse, summary="获取指定模型信息")
async def get_model_info(model_id: str):
    """获取指定模型的详细信息"""
    model = get_model(model_id)
    if not model:
        raise HTTPException(
            status_code=404,
            detail=f"模型 {model_id} 不存在，可用模型：{', '.join(MODEL_REGISTRY.keys())}"
        )
    is_default = model_id == get_current_default_model_id()
    return _build_model_response(model_id, model, is_default)
