import asyncio
import hashlib
import json
import logging
import time
from collections import OrderedDict
from pathlib import Path
from typing import Optional

import httpx
from fastapi import HTTPException
from httpx import Timeout

from app.agent.models import DEFAULT_EMBEDDING_MODEL
from app.core.config import settings

logger = logging.getLogger(__name__)

# 连接池（复用 HTTP 客户端）
_http_client: Optional[httpx.AsyncClient] = None
_http_client_lock = asyncio.Lock()


async def get_http_client() -> httpx.AsyncClient:
    """获取或创建共享的 HTTP 客户端（连接池复用）"""
    global _http_client
    async with _http_client_lock:
        if _http_client is None or _http_client.is_closed:
            _http_client = httpx.AsyncClient(
                timeout=Timeout(360.0, connect=10.0),
                limits=httpx.Limits(max_keepalive_connections=10, max_connections=20)
            )
        return _http_client


async def close_http_client():
    """关闭 HTTP 客户端"""
    global _http_client
    if _http_client and not _http_client.is_closed:
        await _http_client.aclose()
        _http_client = None


# Embedding 本地缓存
_embedding_cache_dir = Path("./cache/embedding_cache")
_embedding_cache_dir.mkdir(parents=True, exist_ok=True)
_EMBEDDING_CACHE_MAXSIZE = 512
_embedding_memory_cache: OrderedDict = OrderedDict()  # {text_hash: vector}
_embedding_memory_ttl = 3600  # 1 小时 TTL
_embedding_memory_expiry: dict = {}  # {text_hash: expire_time}
_disk_cache_cleanup_counter = 0  # 每 N 次新写入触发一次磁盘清理


def _get_embedding_cache_key(text: str, model: str) -> str:
    """计算 embedding 缓存键"""
    raw = f"{model}:{text}"
    return hashlib.sha256(raw.encode('utf-8')).hexdigest()[:16]


def _resolve_embedding_api_key() -> Optional[str]:
    """解析文本向量化使用的 SiliconFlow Key。

    优先环境变量中的全局 Key；未配置时回落到当前请求用户在 API Key 管理中
    保存的 SiliconFlow Key。此前只读全局 Key，导致 UI 里配置了 Key 的用户
    上传知识库仍报「SiliconFlow API Key 未配置」。
    """
    if settings.SILICONFLOW_API_KEY:
        return settings.SILICONFLOW_API_KEY

    from app.utils.logging import get_user_id

    user_id = get_user_id()
    if not user_id:
        return None
    try:
        from app.services.apikey_manager import get_apikey_manager

        manager = get_apikey_manager()
        for meta in manager.list_keys(str(user_id)):
            if meta.provider != "siliconflow":
                continue
            if not meta.enabled or meta.status == "invalid":
                continue
            api_key = manager.get_key(str(user_id), meta.token)
            if api_key:
                return api_key
    except (RuntimeError, ValueError, KeyError, AttributeError, OSError) as e:
        logger.warning(f"读取用户 SiliconFlow Key 失败: {e}")
    return None


def _evict_memory_cache() -> None:
    """内存缓存超限时按 LRU 强制淘汰，不因最旧项未过期而停止。"""
    while len(_embedding_memory_cache) > _EMBEDDING_CACHE_MAXSIZE:
        oldest_key, _ = _embedding_memory_cache.popitem(last=False)
        _embedding_memory_expiry.pop(oldest_key, None)


def _load_embedding_from_disk(cache_key: str) -> list:
    """从磁盘加载 embedding 缓存"""
    cache_file = _embedding_cache_dir / f"{cache_key}.json"
    if cache_file.exists():
        try:
            with open(cache_file, 'r', encoding='utf-8') as f:
                data = json.load(f)
            if time.time() - data.get("timestamp", 0) < 86400:
                return data.get("vector")
        except Exception:
            pass
    return None


def _save_embedding_to_disk(cache_key: str, vector: list):
    """保存 embedding 到磁盘"""
    try:
        cache_file = _embedding_cache_dir / f"{cache_key}.json"
        with open(cache_file, 'w', encoding='utf-8') as f:
            json.dump({"vector": vector, "timestamp": time.time()}, f)
    except Exception:
        pass


def _clean_expired_disk_cache():
    """清理过期的磁盘缓存"""
    now = time.time()
    for cache_file in _embedding_cache_dir.glob("*.json"):
        try:
            with open(cache_file, 'r', encoding='utf-8') as f:
                data = json.load(f)
            if now - data.get("timestamp", 0) > 86400:
                cache_file.unlink()
        except Exception:
            pass


async def get_embedding(text: str, model: str = DEFAULT_EMBEDDING_MODEL) -> list:
    """
    获取文本的嵌入向量（用于语义相似度计算）
    默认使用 BCE embedding base v1，支持中文/英文双语
    
    优化：
    - 内存缓存（1 小时 TTL）
    - 磁盘缓存（24 小时 TTL）
    - 避免重复 API 调用
    """
    _ensure_embedding_model_enabled(model)
    cache_key = _get_embedding_cache_key(text, model)

    # 1. 检查内存缓存
    if cache_key in _embedding_memory_cache:
        if time.time() < _embedding_memory_expiry.get(cache_key, 0):
            _embedding_memory_cache.move_to_end(cache_key)
            return _embedding_memory_cache[cache_key]
        else:
            del _embedding_memory_cache[cache_key]
            if cache_key in _embedding_memory_expiry:
                del _embedding_memory_expiry[cache_key]

    # 2. 检查磁盘缓存
    disk_vector = _load_embedding_from_disk(cache_key)
    if disk_vector is not None:
        # 加载到内存缓存
        _embedding_memory_cache[cache_key] = disk_vector
        _embedding_memory_expiry[cache_key] = time.time() + _embedding_memory_ttl
        _evict_memory_cache()
        return disk_vector

    # 3. 调用 API
    api_key = _resolve_embedding_api_key()
    if not api_key:
        raise HTTPException(
            status_code=401,
            detail="SiliconFlow API Key 未配置，请在 Settings → API Key 管理中添加（用于文本向量化）",
        )
    headers = {
        "Authorization": f"Bearer {api_key}",
        "Content-Type": "application/json"
    }
    data = {
        "model": model,
        "input": text
    }
    # 复用模块级共享客户端，避免每次调用都建连/断连
    client = await get_http_client()
    started_at = time.time()
    try:
        resp = await client.post(
            f"{settings.SILICONFLOW_BASE_URL}/embeddings",
            headers=headers,
            json=data,
            timeout=Timeout(30.0, connect=10.0),
        )
    except Exception as exc:
        await _record_embedding_health(model, False, started_at, str(exc))
        raise
    if resp.status_code != 200:
        await _record_embedding_health(
            model, False, started_at, f"HTTP {resp.status_code}"
        )
        raise HTTPException(status_code=resp.status_code, detail=f"Embedding 失败: {resp.text}")
    try:
        result = resp.json()
        vector = result["data"][0]["embedding"]
    except (ValueError, KeyError, IndexError, TypeError) as exc:
        await _record_embedding_health(model, False, started_at, str(exc))
        raise HTTPException(status_code=502, detail="Embedding 响应结构异常") from exc
    await _record_embedding_health(model, True, started_at)

    # 4. 保存到缓存
    _embedding_memory_cache[cache_key] = vector
    _embedding_memory_cache.move_to_end(cache_key)
    _embedding_memory_expiry[cache_key] = time.time() + _embedding_memory_ttl
    _evict_memory_cache()
    _save_embedding_to_disk(cache_key, vector)

    # 定期清理过期磁盘缓存（每 100 次新写入清理一次）
    # 不能用 len(_embedding_memory_cache) % 100 判断：内存缓存封顶后长度恒定，
    # 该条件可能永不成立，导致磁盘清理不可达。
    global _disk_cache_cleanup_counter
    _disk_cache_cleanup_counter += 1
    if _disk_cache_cleanup_counter >= 100:
        _disk_cache_cleanup_counter = 0
        _clean_expired_disk_cache()

    return vector


def _ensure_embedding_model_enabled(model: str) -> None:
    """嵌入模型被管理员禁用时快速失败，并给出可操作提示。"""
    try:
        from app.services.model_config_manager import get_model_config_manager

        configured = get_model_config_manager().get_model_by_name(model)
        if configured is not None and not configured.enabled:
            raise HTTPException(
                status_code=503,
                detail=(
                    f"文本向量化模型 {model} 已被禁用："
                    "请到「设置 → 统一模型配置」启用该模型后重试"
                ),
            )
    except HTTPException:
        raise
    except (RuntimeError, ValueError, KeyError, AttributeError, OSError):
        # 配置读取失败不能阻断向量化主链路
        return


async def _record_embedding_health(
    model: str, success: bool, started_at: float, error: str = ""
) -> None:
    from app.utils.model_health import record_model_health

    await record_model_health(
        model, success, (time.time() - started_at) * 1000, error
    )
