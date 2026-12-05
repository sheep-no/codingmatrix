"""
速率限制中间件

防止暴力破解、API 滥用和 DDoS 攻击

支持多级限流策略：
- 全局限流
- IP 限流
- 用户限流
- 端点限流
"""
import json
import threading
import time
from collections import defaultdict
from typing import Dict, List, Optional, Tuple

from fastapi import status
from jose import jwt

from app.core.config import settings
from app.services.rate_limit_config import rate_limit_config


class RateLimitTier:
    """限流层级"""

    GLOBAL = "global"
    IP = "ip"
    USER = "user"
    ENDPOINT = "endpoint"


def _endpoint_bucket(endpoint: str) -> str:
    """端点限流桶 key：命中规则时按规则前缀聚合，否则退回原始路径。

    若始终用完整 raw path 作 key，带路径参数的请求会各自成桶，
    既永远凑不满端点配额，也让 _history 随 URL 多样性膨胀。
    """
    matched = rate_limit_config.resolve_endpoint_key(endpoint)
    return matched if matched is not None else endpoint


class RateLimiter:
    """
    内存中的速率限制器

    支持多级限流：全局 → IP → 用户 → 端点
    注意：生产环境建议使用 Redis 实现分布式限流
    """

    def __init__(self):
        self._history: Dict[str, List[float]] = defaultdict(list)
        self._lock = threading.Lock()
        self._config = rate_limit_config
        self._last_sweep = 0.0

    def _cleanup_old_records(self, key: str, window_start: float):
        """清理过期记录（需要持有锁）"""
        self._history[key] = [
            ts for ts in self._history[key]
            if ts > window_start
        ]
        if not self._history[key]:
            del self._history[key]

    def _prune_stale_keys(self, current_time: float):
        """清扫所有过期键（需要持有锁，最多每秒一次）。

        key 里带时间桶（如 ip:1.2.3.4:12345），窗口滚动后旧桶不再被访问，
        只清理当前 key 会让旧桶无限累积。这里按最大窗口全量清扫，
        删除记录已全部过期的 key，避免内存无界增长。
        """
        if current_time - self._last_sweep < 1.0:
            return
        self._last_sweep = current_time
        cutoff = current_time - self._config.max_window
        stale = [
            key for key, records in self._history.items()
            if not any(ts > cutoff for ts in records)
        ]
        for key in stale:
            del self._history[key]

    def check_multi_tier(
        self,
        ip: str,
        user_id: Optional[str],
        endpoint: str
    ) -> Tuple[bool, str, int, int]:
        """
        多级限流检查

        检查顺序：全局 → IP → 用户 → 端点

        Returns:
            Tuple[是否超限, 触发的层级, 限制数, 窗口秒数]
        """
        if not self._config.enabled:
            return (False, "", 0, 0)

        current_time = time.time()

        global_limit, global_window = self._config.global_limit
        ip_limit, ip_window = self._config.ip_limit
        user_limit, user_window = self._config.user_limit
        endpoint_limit, endpoint_window = self._config.get_endpoint_rule(endpoint)
        endpoint_bucket = _endpoint_bucket(endpoint)

        global_key = f"global:{int(current_time / global_window)}"
        ip_key = f"ip:{ip}:{int(current_time / ip_window)}"
        user_key = f"user:{user_id}:{int(current_time / user_window)}" if user_id else None
        endpoint_key = f"ep:{endpoint_bucket}:{int(current_time / endpoint_window)}"

        with self._lock:
            self._prune_stale_keys(current_time)
            self._cleanup_old_records(global_key, current_time - global_window)
            self._cleanup_old_records(ip_key, current_time - ip_window)
            if user_key:
                self._cleanup_old_records(user_key, current_time - user_window)
            self._cleanup_old_records(endpoint_key, current_time - endpoint_window)

            global_count = len(self._history[global_key])
            ip_count = len(self._history[ip_key])
            user_count = len(self._history[user_key]) if user_key else 0
            endpoint_count = len(self._history[endpoint_key])

            if global_count >= global_limit:
                return (True, RateLimitTier.GLOBAL, global_limit, global_window)
            if ip_count >= ip_limit:
                return (True, RateLimitTier.IP, ip_limit, ip_window)
            if user_id and user_count >= user_limit:
                return (True, RateLimitTier.USER, user_limit, user_window)
            if endpoint_count >= endpoint_limit:
                return (True, RateLimitTier.ENDPOINT, endpoint_limit, endpoint_window)

            self._history[global_key].append(current_time)
            self._history[ip_key].append(current_time)
            if user_key:
                self._history[user_key].append(current_time)
            self._history[endpoint_key].append(current_time)

            return (False, "", 0, 0)

    def get_usage(
        self,
        ip: str,
        user_id: Optional[str],
        endpoint: str,
    ) -> List[Tuple[str, int, int, int]]:
        """返回各层级当前用量，供成功响应写限流头。

        Returns:
            [(层级, 当前计数, 限制数, 窗口秒数), ...]
        """
        if not self._config.enabled:
            return []

        current_time = time.time()
        global_limit, global_window = self._config.global_limit
        ip_limit, ip_window = self._config.ip_limit
        user_limit, user_window = self._config.user_limit
        endpoint_limit, endpoint_window = self._config.get_endpoint_rule(endpoint)
        endpoint_bucket = _endpoint_bucket(endpoint)

        global_key = f"global:{int(current_time / global_window)}"
        ip_key = f"ip:{ip}:{int(current_time / ip_window)}"
        user_key = f"user:{user_id}:{int(current_time / user_window)}" if user_id else None
        endpoint_key = f"ep:{endpoint_bucket}:{int(current_time / endpoint_window)}"

        with self._lock:
            self._cleanup_old_records(global_key, current_time - global_window)
            self._cleanup_old_records(ip_key, current_time - ip_window)
            if user_key:
                self._cleanup_old_records(user_key, current_time - user_window)
            self._cleanup_old_records(endpoint_key, current_time - endpoint_window)

            usages = [
                (RateLimitTier.GLOBAL, len(self._history[global_key]), global_limit, global_window),
                (RateLimitTier.IP, len(self._history[ip_key]), ip_limit, ip_window),
            ]
            if user_key:
                usages.append((
                    RateLimitTier.USER,
                    len(self._history[user_key]),
                    user_limit,
                    user_window,
                ))
            usages.append((
                RateLimitTier.ENDPOINT,
                len(self._history[endpoint_key]),
                endpoint_limit,
                endpoint_window,
            ))
        return usages

    def get_stats(self) -> Dict:
        """获取限流统计信息"""
        with self._lock:
            return {
                "enabled": self._config.enabled,
                "total_keys": len(self._history),
                "config": self._config.to_dict()
            }


rate_limiter = RateLimiter()


class RateLimitMiddleware:
    """速率限制中间件（纯 ASGI 实现）

    为什么不用 BaseHTTPMiddleware:
    - 同 RequestLoggingMiddleware，避免 cancel scope 传播到 DB 层
    """

    SKIP_PATHS = {
        "/health",
        "/ready",
        "/live",
        "/docs",
        "/openapi.json",
        "/favicon.ico",
        "/api/v1/health",
        "/api/v1/health/ready",
        "/api/v1/health/live",
    }

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        import os
        if os.getenv("ENV") == "testing":
            await self.app(scope, receive, send)
            return

        path = scope.get("path", "")

        if path in self.SKIP_PATHS:
            await self.app(scope, receive, send)
            return

        if not rate_limit_config.enabled:
            await self.app(scope, receive, send)
            return

        # 解析 IP / 用户 ID（从 headers 中提取 Authorization）
        client = scope.get("client")
        ip = client[0] if client else ""
        user_id = _extract_user_id_from_scope(scope)

        endpoint = path

        is_limited, tier, limit, window = rate_limiter.check_multi_tier(
            ip, user_id, endpoint
        )

        if is_limited:
            tier_names = {
                RateLimitTier.GLOBAL: "全局",
                RateLimitTier.IP: "IP",
                RateLimitTier.USER: "用户",
                RateLimitTier.ENDPOINT: "端点",
            }
            payload = {
                "code": "RATE_LIMITED",
                "message": f"{tier_names.get(tier, tier)}限制：{limit}次/{window}秒",
                "details": {
                    # 与响应头 retry-after 保持一致：窗口内已超限，客户端应等待
                    # 一个完整窗口再重试，避免按更短的 body 值重试仍撞墙。
                    "retry_after": window,
                    "tier": tier,
                    "limit": limit,
                    "window": window,
                },
            }
            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            await send({
                "type": "http.response.start",
                "status": status.HTTP_429_TOO_MANY_REQUESTS,
                "headers": [
                    (b"content-type", b"application/json; charset=utf-8"),
                    (b"content-length", str(len(body)).encode()),
                    (b"retry-after", str(window).encode()),
                    (b"x-ratelimit-limit", str(limit).encode()),
                    (b"x-ratelimit-remaining", b"0"),
                    (b"x-ratelimit-tier", tier.encode()),
                ],
            })
            await send({
                "type": "http.response.body",
                "body": body,
                "more_body": False,
            })
            return

        # 包装 send 注入剩余配额响应头。取各层级里剩余比例最小的一档，
        # 避免端点 60 覆盖用户 50，导致头信息与实际限流阈值不一致。
        usages = rate_limiter.get_usage(ip, user_id, endpoint)
        if usages:
            effective_tier, eff_limit, eff_remaining = min(
                (
                    (tier, limit, max(0, limit - count))
                    for tier, count, limit, window in usages
                ),
                key=lambda item: (item[2] / item[1]) if item[1] else 1.0,
            )
        else:
            effective_tier, eff_limit, eff_remaining = "", 0, 0

        async def send_wrapper(message):
            if message["type"] == "http.response.start":
                headers = list(message.get("headers", []))
                if eff_limit:
                    headers.append((b"x-ratelimit-limit", str(eff_limit).encode()))
                    headers.append((b"x-ratelimit-remaining", str(eff_remaining).encode()))
                    headers.append((b"x-ratelimit-tier", effective_tier.encode()))
                message["headers"] = headers
            await send(message)

        await self.app(scope, receive, send_wrapper)


def _extract_user_id_from_scope(scope) -> Optional[str]:
    """从 ASGI scope headers 中提取 JWT sub"""
    raw_headers = scope.get("headers", [])
    for k, v in raw_headers:
        if k == b"authorization":
            auth_header = v.decode("latin-1")
            if auth_header.startswith("Bearer "):
                try:
                    token = auth_header[7:]
                    payload = jwt.decode(token, settings.SECRET_KEY, algorithms=[settings.ALGORITHM])
                    sub = payload.get("sub")
                    if sub:
                        return sub
                except Exception:
                    return None
    return None


class LoginAttemptTracker:
    """跟踪登录失败尝试（线程安全）"""

    def __init__(self):
        self.failed_attempts: Dict[str, List[float]] = defaultdict(list)
        self._lock = threading.Lock()
        self.max_attempts = 5
        self.window_seconds = 300
        self._last_sweep = 0.0

    def _prune_stale_keys(self, current_time: float):
        """清扫所有过期键（需要持有锁，最多每秒一次）。

        键里包含客户端可控的 email，攻击者可用不同邮箱逐个制造新键；仅在被
        查询的键上清理会让这些键永久留存，内存无界增长。这里按窗口全量清扫。
        """
        if current_time - self._last_sweep < 1.0:
            return
        self._last_sweep = current_time
        cutoff = current_time - self.window_seconds
        stale = [
            key for key, records in self.failed_attempts.items()
            if not any(ts > cutoff for ts in records)
        ]
        for key in stale:
            del self.failed_attempts[key]

    def record_failed_attempt(self, identifier: str):
        """记录失败尝试（线程安全）"""
        current_time = time.time()
        with self._lock:
            self._prune_stale_keys(current_time)
            self.failed_attempts[identifier].append(current_time)

    def is_blocked(self, identifier: str) -> bool:
        """检查是否被封锁（线程安全）"""
        current_time = time.time()
        window_start = current_time - self.window_seconds

        with self._lock:
            attempts = [
                ts for ts in self.failed_attempts.get(identifier, [])
                if ts > window_start
            ]
            # 列表清空后删除键，避免为每个出现过的用户名/IP 永久保留空列表
            if not attempts:
                self.failed_attempts.pop(identifier, None)
                return False
            self.failed_attempts[identifier] = attempts
            return len(attempts) >= self.max_attempts

    def clear_failed_attempts(self, identifier: str):
        """登录成功后清除失败记录（线程安全）"""
        with self._lock:
            self.failed_attempts.pop(identifier, None)


login_tracker = LoginAttemptTracker()


def check_login_rate_limit(identifier: str) -> bool:
    """
    检查登录尝试限制

    测试环境中跳过限制（ENV=testing）

    Args:
        identifier: 用户名或 IP

    Returns:
        bool: 是否允许尝试（True 表示允许）
    """
    import os
    if os.getenv("ENV") == "testing":
        return True
    if login_tracker.is_blocked(identifier):
        return False
    return True


def record_login_failure(identifier: str):
    """记录登录失败"""
    login_tracker.record_failed_attempt(identifier)


def record_login_success(identifier: str):
    """登录成功后清除记录"""
    login_tracker.clear_failed_attempts(identifier)
