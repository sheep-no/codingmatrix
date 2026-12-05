"""
动态供应商 API 路由

端点：
- POST /api/v1/providers - 添加供应商
- GET /api/v1/providers - 获取供应商列表
- GET /api/v1/providers/{id} - 获取供应商详情
- DELETE /api/v1/providers/{id} - 删除供应商
- PUT /api/v1/providers/{id}/toggle - 启用/禁用
- POST /api/v1/providers/{id}/sync - 同步模型列表
- POST /api/v1/providers/{id}/test - 测试连接
"""
import logging
import time

import httpx
from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import BaseModel, Field

from app.utils.aicloud.dynamic_provider import (
    MODEL_CACHE_TTL,
    fetch_models_anthropic,
    fetch_models_openai,
    get_dynamic_provider_manager,
)
from app.utils.crypto import get_rsa_key_manager
from app.utils.rate_limiter import limiter
from app.utils.security import verify_token
from app.utils.url_safety import check_outbound_url

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/api/v1/providers", tags=["动态供应商管理"])


def _describe_connect_error(exc: Exception) -> str:
    """把底层网络异常转成面向前端用户的中文提示。"""
    detail = str(exc)
    lowered = detail.lower()
    dns_markers = (
        "name or service not known",
        "nodename nor servname",
        "getaddrinfo",
        "temporary failure in name resolution",
        "name resolution",
    )
    if any(marker in lowered for marker in dns_markers):
        return "域名解析失败，请检查接口地址是否正确"
    return f"无法连接到服务器，请检查接口地址和网络（{detail[:100]}）"


class AddProviderRequest(BaseModel):
    name: str = Field(..., description="供应商名称")
    base_url: str = Field(..., description="API Base URL")
    protocol: str = Field(..., description="协议类型: openai / anthropic")
    encrypted_api_key: str = Field(..., description="RSA 加密的 API Key")


class ProviderResponse(BaseModel):
    id: str
    name: str
    base_url: str
    protocol: str
    enabled: bool
    models: list[str]
    last_sync: float
    sync_error: str


class AddProviderResponse(BaseModel):
    id: str
    name: str
    message: str


class SyncResponse(BaseModel):
    count: int
    error: str = ""
    message: str


class TestResponse(BaseModel):
    success: bool
    message: str


@router.post("", summary="添加动态供应商")
@limiter.limit("10/minute")
async def add_provider(request: Request, body: AddProviderRequest, token: dict = Depends(verify_token)):
    # 权限检查：需要管理员权限
    if token.get("permission_level") not in ("admin", "superadmin"):
        raise HTTPException(status_code=403, detail="需要管理员权限")
    manager = get_dynamic_provider_manager()
    
    if body.protocol not in ("openai", "anthropic"):
        raise HTTPException(status_code=400, detail="protocol 必须是 openai 或 anthropic")

    url_error = check_outbound_url(body.base_url)
    if url_error:
        raise HTTPException(status_code=400, detail=url_error)

    try:
        api_key = get_rsa_key_manager().decrypt(body.encrypted_api_key).strip()
    except Exception:
        raise HTTPException(status_code=400, detail="API Key 解密失败")
    if len(api_key) < 10:
        raise HTTPException(status_code=400, detail="API Key 格式无效")
    
    provider = manager.add(
        name=body.name,
        base_url=body.base_url,
        protocol=body.protocol,
        api_key=api_key,
        owner_id=str(token.get("sub", "default_user")),
    )
    
    return AddProviderResponse(
        id=provider.id,
        name=provider.name,
        message=f"供应商 {provider.name} 已添加，base_url: {provider.base_url}",
    )


@router.get("", summary="获取供应商列表")
@limiter.limit("30/minute")
async def list_providers(request: Request, token: dict = Depends(verify_token)):
    manager = get_dynamic_provider_manager()
    owner_id = str(token.get("sub", "default_user"))
    providers = manager.list(owner_id)
    
    return [
        ProviderResponse(
            id=p.id,
            name=p.name,
            base_url=p.base_url,
            protocol=p.protocol.value,
            enabled=p.enabled,
            models=[m.id for m in p.models],
            last_sync=p.last_sync,
            sync_error=p.sync_error,
        )
        for p in providers
    ]


@router.get("/{pid}", summary="获取供应商详情")
@limiter.limit("30/minute")
async def get_provider(request: Request, pid: str, token: dict = Depends(verify_token)):
    manager = get_dynamic_provider_manager()
    p = manager.get(pid, str(token.get("sub", "default_user")))
    if not p:
        raise HTTPException(status_code=404, detail="供应商不存在")
    
    return ProviderResponse(
        id=p.id, name=p.name, base_url=p.base_url,
        protocol=p.protocol.value, enabled=p.enabled,
        models=[m.id for m in p.models],
        last_sync=p.last_sync, sync_error=p.sync_error,
    )


@router.delete("/{pid}", summary="删除供应商")
@limiter.limit("10/minute")
async def delete_provider(request: Request, pid: str, token: dict = Depends(verify_token)):
    if token.get("permission_level") not in ("admin", "superadmin"):
        raise HTTPException(status_code=403, detail="需要管理员权限")
    manager = get_dynamic_provider_manager()
    if not manager.delete(pid, str(token.get("sub", "default_user"))):
        raise HTTPException(status_code=404, detail="供应商不存在")
    return {"message": "供应商已删除"}


@router.put("/{pid}/toggle", summary="启用/禁用供应商")
@limiter.limit("20/minute")
async def toggle_provider(request: Request, pid: str, token: dict = Depends(verify_token)):
    if token.get("permission_level") not in ("admin", "superadmin"):
        raise HTTPException(status_code=403, detail="需要管理员权限")
    manager = get_dynamic_provider_manager()
    if not manager.toggle(pid, str(token.get("sub", "default_user"))):
        raise HTTPException(status_code=404, detail="供应商不存在")
    p = manager.get(pid)
    return {"message": f"供应商已{'启用' if p.enabled else '禁用'}", "enabled": p.enabled}


@router.post("/{pid}/sync", summary="同步模型列表")
@limiter.limit("10/minute")
async def sync_models(request: Request, pid: str, token: dict = Depends(verify_token), force: bool = False):
    if token.get("permission_level") not in ("admin", "superadmin"):
        raise HTTPException(status_code=403, detail="需要管理员权限")
    manager = get_dynamic_provider_manager()
    provider = manager.get(pid, str(token.get("sub", "default_user")))
    if not provider:
        raise HTTPException(status_code=404, detail="供应商不存在")
    
    # 检查缓存（除非 force=True）
    if not force and provider.last_sync > 0:
        elapsed = time.time() - provider.last_sync
        if elapsed < MODEL_CACHE_TTL:
            return SyncResponse(
                count=len(provider.models),
                message=f"模型列表已缓存（{int(elapsed)}s 前同步）",
            )
    
    try:
        if provider.protocol.value == "anthropic":
            models = await fetch_models_anthropic(provider)
        else:
            models = await fetch_models_openai(provider)
        
        if not models:
            error_msg = "接口未返回任何模型，请检查接口地址与协议类型"
            provider.sync_error = error_msg
            return SyncResponse(
                count=0,
                error=error_msg,
                message=f"模型同步失败: {error_msg}",
            )

        provider.models = models
        provider.last_sync = time.time()
        provider.sync_error = ""

        return SyncResponse(
            count=len(models),
            message=f"已同步 {len(models)} 个模型",
        )
    except Exception as e:
        if isinstance(e, httpx.TimeoutException):
            error_msg = "请求超时，请检查接口地址或稍后重试"
        elif isinstance(e, httpx.ConnectError):
            error_msg = _describe_connect_error(e)
        else:
            error_msg = str(e)
        provider.sync_error = error_msg
        logger.error(f"模型同步失败 ({provider.name}): {error_msg}")
        return SyncResponse(
            count=len(provider.models),
            error=error_msg,
            message=f"模型同步失败: {error_msg}",
        )


@router.post("/{pid}/test", summary="测试连接")
@limiter.limit("20/minute")
async def test_connection(request: Request, pid: str, token: dict = Depends(verify_token)):
    manager = get_dynamic_provider_manager()
    provider = manager.get(pid, str(token.get("sub", "default_user")))
    if not provider:
        raise HTTPException(status_code=404, detail="供应商不存在")
    
    try:
        if provider.protocol.value == "anthropic":
            url = f"{provider.base_url}/messages"
            headers = {
                "x-api-key": provider.api_key,
                "anthropic-version": "2023-06-01",
                "content-type": "application/json",
            }
            payload = {
                "model": "claude-3-haiku-20240307",
                "max_tokens": 10,
                "messages": [{"role": "user", "content": "Hi"}],
            }
        else:
            url = f"{provider.base_url}/chat/completions"
            headers = {
                "Authorization": f"Bearer {provider.api_key}",
                "Content-Type": "application/json",
            }
            payload = {
                "model": "gpt-3.5-turbo",
                "messages": [{"role": "user", "content": "Hi"}],
                "max_tokens": 10,
            }

        # 纵深防御：与 add/sync 路径一致，向用户可控 base_url 发请求前再做一次
        # 出站校验，避免该端点或库函数被其他调用方误用时打到内网或元数据地址。
        url_error = check_outbound_url(url)
        if url_error:
            return TestResponse(success=False, message=url_error)

        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.post(url, headers=headers, json=payload)
            
            if resp.status_code == 200:
                return TestResponse(success=True, message="连接成功")
            elif resp.status_code == 401:
                return TestResponse(success=False, message="API Key 无效")
            elif resp.status_code == 403:
                return TestResponse(success=False, message="权限不足")
            elif resp.status_code == 429:
                return TestResponse(success=False, message="请求频率过高")
            else:
                return TestResponse(success=False, message=f"HTTP {resp.status_code}: {resp.text[:100]}")
    except httpx.TimeoutException:
        return TestResponse(success=False, message="请求超时")
    except httpx.ConnectError as e:
        return TestResponse(success=False, message=_describe_connect_error(e))
    except httpx.RequestError as e:
        return TestResponse(success=False, message=_describe_connect_error(e))
    except Exception as e:
        return TestResponse(success=False, message=f"连接失败: {str(e)}")
