"""Token 吊销黑名单（Redis denylist）。

JWT 无状态，签发后无法作废。登出时把 token 的 sha256 摘要写入 Redis，TTL 设为
token 剩余有效期；`verify_token` / `verify_token_ws` / `/refresh` 校验时查这份
黑名单，命中即拒绝。

除单 token 吊销外，还支持按用户吊销：重置密码后写入该用户的签发时间下限，
签发时间早于下限的 access/refresh token 全部失效，无需逐个 token 落库。

Redis 不可用时按 fail-open 处理（视为未吊销）并告警：与仓库其余 Redis 降级
策略一致，可用性优先；此时吊销能力弱化为仅当前进程内不可用。
"""
import hashlib
import logging
import time
from typing import Optional

from app.core.config import settings

logger = logging.getLogger(__name__)

try:  # Redis 客户端可选；未安装时按 fail-open 处理。
    from redis.exceptions import RedisError
except ImportError:  # pragma: no cover - 依赖缺失时的降级分支
    RedisError = OSError

_KEY_PREFIX = "token_denylist:"
_USER_CUTOFF_PREFIX = "token_denylist:user_cutoff:"
_DEFAULT_REDIS_URL = "redis://localhost:6379/0"
# 用户级吊销需要覆盖该用户所有已签发 token 的剩余寿命。refresh token 为 7 天，
# access token 默认更短；这里取 7 天并额外留一点余量，避免临界秒漏吊销。
_USER_CUTOFF_TTL_SECONDS = 7 * 24 * 60 * 60 + 60
_client = None


def _token_key(token: str) -> str:
    digest = hashlib.sha256(token.encode("utf-8")).hexdigest()
    return f"{_KEY_PREFIX}{digest}"


def _user_cutoff_key(user_id) -> str:
    return f"{_USER_CUTOFF_PREFIX}{user_id}"


def _get_client():
    global _client
    if _client is None:
        try:
            import redis.asyncio as aioredis
        except ImportError:
            logger.warning("redis.asyncio 不可用，Token 吊销黑名单降级为 no-op")
            return None
        url = (getattr(settings, "REDIS_URL", "") or "").strip() or _DEFAULT_REDIS_URL
        _client = aioredis.from_url(
            url,
            decode_responses=True,
            socket_timeout=1.0,
            socket_connect_timeout=1.0,
        )
    return _client


def set_denylist_client(client) -> None:
    """注入客户端；测试或需要复用既有连接时使用。"""
    global _client
    _client = client


async def revoke_token(token: Optional[str], ttl_seconds: int) -> bool:
    """把 token 写入黑名单；ttl_seconds<=0 表示已过期，无需吊销。"""
    if not token or ttl_seconds <= 0:
        return False
    client = _get_client()
    if client is None:
        return False
    try:
        await client.setex(_token_key(token), ttl_seconds, "1")
        return True
    except Exception as e:
        logger.warning(f"Token 吊销写入失败：{e}")
        return False


async def is_token_revoked(token: Optional[str]) -> bool:
    """token 是否已被吊销；Redis 异常时按未吊销处理（fail-open）。"""
    if not token:
        return False
    client = _get_client()
    if client is None:
        return False
    try:
        return bool(await client.exists(_token_key(token)))
    except Exception as e:
        logger.warning(f"Token 吊销查询失败，按未吊销处理：{e}")
        return False


async def revoke_user_tokens(user_id, ttl_seconds: Optional[int] = None) -> bool:
    """吊销用户在指定时刻之前签发的全部 token。

    以当前时间作为签发下限写入 Redis，校验时比较 token 的 `iat`。
    `ttl_seconds<=0` 表示无需保留下限。
    """
    if user_id is None or str(user_id) == "":
        return False
    ttl = _USER_CUTOFF_TTL_SECONDS if ttl_seconds is None else ttl_seconds
    if ttl <= 0:
        return False
    client = _get_client()
    if client is None:
        return False
    try:
        # JWT 的 iat 只有秒级精度。下限取「当前秒 + 1」，确保重置当秒内签发的
        # 旧 token 也被判为失效；下一整秒起签发的新 token 才放行。
        await client.setex(_user_cutoff_key(user_id), ttl, int(time.time()) + 1)
        return True
    except (RedisError, OSError, ValueError, TypeError, RuntimeError) as e:
        logger.warning(f"用户 Token 吊销写入失败：{e}")
        return False


async def is_user_token_revoked(user_id, issued_at) -> bool:
    """用户级签发下限是否已覆盖该 token；Redis 异常时按未吊销处理（fail-open）。

    `issued_at` 早于重置时刻的 token 视为失效。缺失 `iat` 时无法判定，按未吊销处理。
    """
    if user_id is None or str(user_id) == "":
        return False
    if issued_at is None:
        return False
    try:
        issued_seconds = int(float(issued_at))
    except (TypeError, ValueError):
        return False
    client = _get_client()
    if client is None:
        return False
    try:
        cutoff = await client.get(_user_cutoff_key(user_id))
        if cutoff is None:
            return False
        return issued_seconds < int(cutoff)
    except (RedisError, OSError, ValueError, TypeError, RuntimeError) as e:
        logger.warning(f"用户 Token 吊销查询失败，按未吊销处理：{e}")
        return False
