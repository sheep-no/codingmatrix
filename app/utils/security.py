import logging
import re
import secrets
from datetime import datetime, timedelta, timezone
from typing import Optional

import bcrypt
from fastapi import Depends, HTTPException
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from jose import JWTError, jwt
from starlette import status

from app.core.config import settings

logger = logging.getLogger(__name__)

security = HTTPBearer()
optional_security = HTTPBearer(auto_error=False)
metrics_security = HTTPBearer(auto_error=False)
WS_TOKEN_EXPIRED = 4001
WS_TOKEN_REFRESH_EXPIRED = 4003
# bcrypt 只使用输入的前 72 字节，超出部分被静默丢弃会导致不同密码碰撞。
BCRYPT_MAX_PASSWORD_BYTES = 72


def validate_password_strength(password: str) -> tuple[bool, str]:
    """验证密码强度"""
    if len(password) < 8:
        return False, "密码长度至少为 8 个字符"

    if len(password.encode("utf-8")) > BCRYPT_MAX_PASSWORD_BYTES:
        return False, f"密码长度不能超过 {BCRYPT_MAX_PASSWORD_BYTES} 字节"
    
    if not re.search(r'[A-Z]', password):
        return False, "密码必须包含大写字母"
    
    if not re.search(r'[a-z]', password):
        return False, "密码必须包含小写字母"
    
    if not re.search(r'\d', password):
        return False, "密码必须包含数字"
    
    if not re.search(r'[!@#$%^&*(),.?":{}|<>_\-+=\[\]\\;\'`~]', password):
        return False, "密码必须包含特殊字符"
    
    common_passwords = [
        'password', '123456', '12345678', '123456789', '1234567890',
        'qwerty', 'abc123', 'password123', 'password1234',
        'admin', 'admin123', 'admin1234', 'root', 'root123',
        'letmein', 'welcome', 'monkey', '12345', '1234',
        'dragon', 'master', 'hello', 'charlie', 'donald',
        'qwerty123', 'passw0rd', 'p@ssword', 'p@ssw0rd',
        'iloveyou', 'shadow', 'sunshine', 'princess', 'football',
        'michael', 'jennifer', 'jordan', 'superman', 'batman'
    ]
    if password.lower() in common_passwords:
        return False, "密码过于简单，请使用更复杂的密码"
    
    return True, "密码强度符合要求"


def hash_password(password: str) -> str:
    password_bytes = password.encode("utf-8")
    if len(password_bytes) > BCRYPT_MAX_PASSWORD_BYTES:
        raise ValueError(f"密码长度不能超过 {BCRYPT_MAX_PASSWORD_BYTES} 字节")
    salt = bcrypt.gensalt(rounds=12)
    hashed = bcrypt.hashpw(password_bytes, salt)
    return hashed.decode("utf-8")


def verify_password(password: str, hashed_password: str) -> bool:
    if not hashed_password or not hashed_password.startswith("$2b$"):
        return False
    password_bytes = password.encode('utf-8')
    if len(password_bytes) > BCRYPT_MAX_PASSWORD_BYTES:
        # 截断比较会让仅前 72 字节相同的不同密码通过校验，直接拒绝。
        return False
    hashed_password_bytes = hashed_password.encode('utf-8')
    return bcrypt.checkpw(password_bytes, hashed_password_bytes)


# 恒定存在的 bcrypt 哈希，用于用户不存在时执行一次等价的校验，
# 避免登录接口因跳过 bcrypt 而在响应时间上暴露账号是否存在。
DUMMY_PASSWORD_HASH = "$2b$12$GAMJWkRLkW4cQZUZjkpWFuouXhfz4ScpSj2ENxip8DvACzkiaiqXG"


def create_access_token(sub: str, permission_level: str, 
                        expires_delta: Optional[timedelta] = None,
                        role: str = "user",
                        extra_claims: Optional[dict] = None) -> str:
    now = datetime.now(timezone.utc)
    expire = now + (expires_delta or timedelta(minutes=settings.ACCESS_TOKEN_EXPIRE_MINUTES))
    # refresh_until 是过期 access token 的刷新窗口上限；当配置的 access 有效期
    # 超过默认 5 天时，不得让刷新窗口早于 token 自身的 exp，否则语义反转。
    refresh_until = max(now + timedelta(days=5), expire)
    payload = {
        "sub": sub, 
        "exp": expire, 
        "iat": now,
        "type": "access",
        "refresh_until": int(refresh_until.timestamp()),
        "permission_level": permission_level or "normal",
        "role": role
    }
    if extra_claims:
        payload.update(extra_claims)
    return jwt.encode(payload, settings.SECRET_KEY, algorithm=settings.ALGORITHM)


def _decode_and_validate_token(token: str, verify_expiry: bool = True) -> tuple[bool, dict | None, int | None, str | None]:
    """
    解码并验证 token，返回 (成功, payload, 错误码, 错误信息)
    用于统一 verify_token 和 verify_token_ws 的逻辑
    """
    try:
        payload = jwt.decode(token, settings.SECRET_KEY, algorithms=[settings.ALGORITHM])
    except JWTError:
        try:
            unverified_payload = jwt.decode(token, settings.SECRET_KEY, algorithms=[settings.ALGORITHM], options={'verify_exp': False})
            refresh_until = unverified_payload.get("refresh_until")
            now = datetime.now(timezone.utc).timestamp()

            if not refresh_until or now > refresh_until:
                return False, None, WS_TOKEN_REFRESH_EXPIRED, "Token 已超过 5 天刷新期限，请重新登录"
            else:
                return False, None, WS_TOKEN_EXPIRED, "Token 已过期，请刷新"

        except JWTError:
            return False, None, status.WS_1008_POLICY_VIOLATION, "Token 无效"
        except (ValueError, TypeError, RuntimeError, OSError) as e:
            logger.warning(f"Token 解析异常: {e}")
            return False, None, status.WS_1008_POLICY_VIOLATION, "Token 无效"

    if verify_expiry:
        now = datetime.now(timezone.utc).timestamp()
        refresh_until = payload.get("refresh_until")
        if not refresh_until or now > refresh_until:
            return False, None, WS_TOKEN_REFRESH_EXPIRED, "Token 已超过 5 天刷新期限，请重新登录"

    return True, payload, None, None


async def _verify_access_token_value(token: str) -> dict:
    """校验 access token 并返回 payload，供必选/可选鉴权依赖复用。"""
    success, payload, error_code, error_msg = _decode_and_validate_token(token)

    if not success:
        if error_code == WS_TOKEN_EXPIRED:
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail=error_msg)
        elif error_code == WS_TOKEN_REFRESH_EXPIRED:
            raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail=error_msg)
        else:
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail=error_msg)

    # 验证 token 类型必须为 access
    if payload.get("type") != "access":
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="无效的 token 类型")

    # 已登出/吊销的 token 直接拒绝，避免 access token 在剩余有效期内继续可用。
    from app.utils.token_denylist import is_token_revoked, is_user_token_revoked
    if await is_token_revoked(token):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Token 已失效，请重新登录")
    if await is_user_token_revoked(payload.get("sub"), payload.get("iat")):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Token 已失效，请重新登录")

    # 写入请求级用户上下文，供动态供应商路由等按用户隔离（模型路由不能读到他人 provider）。
    from app.utils.logging import set_user_id
    set_user_id(payload.get("sub"))

    return payload


async def verify_token(credentials: HTTPAuthorizationCredentials = Depends(security)) -> dict:
    return await _verify_access_token_value(credentials.credentials)


async def optional_verify_token(
    credentials: Optional[HTTPAuthorizationCredentials] = Depends(optional_security),
) -> Optional[dict]:
    """有 Bearer 时按正常规则校验，没有 Bearer 时返回 None。

    供登出这类允许 Cookie 会话的端点使用：缺少 Bearer 不能由依赖层直接 401。
    """
    if credentials is None:
        return None
    return await _verify_access_token_value(credentials.credentials)


async def verify_metrics_access(
    credentials: Optional[HTTPAuthorizationCredentials] = Depends(metrics_security),
) -> dict:
    """Allow the long-lived metrics token or a normal JWT for monitoring endpoints."""
    token = credentials.credentials.strip() if credentials is not None else ""
    expected = settings.METRICS_TOKEN.strip()
    # compare_digest 对非 ASCII str 会抛 TypeError，统一转 bytes 比较。
    if expected and token and secrets.compare_digest(
        token.encode("utf-8"), expected.encode("utf-8")
    ):
        return {"sub": "metrics", "type": "metrics"}
    if credentials is None:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="缺少监控访问令牌",
        )
    return await verify_token(credentials)


def require_superadmin(payload: dict = Depends(verify_token)) -> dict:
    """验证用户是否为超级管理员"""
    if payload.get("permission_level") != "superadmin":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="需要超级管理员权限"
        )
    return payload


async def verify_token_ws(token: str) -> tuple[bool, dict | None, int | None, str | None]:
    """返回：(是否成功，payload, 关闭码，原因)"""
    valid, payload, close_code, reason = _decode_and_validate_token(token)
    if not valid:
        return valid, payload, close_code, reason

    from app.utils.token_denylist import is_token_revoked, is_user_token_revoked
    if await is_token_revoked(token):
        return False, None, WS_TOKEN_EXPIRED, "Token 已失效，请重新登录"
    if await is_user_token_revoked(payload.get("sub"), payload.get("iat")):
        return False, None, WS_TOKEN_EXPIRED, "Token 已失效，请重新登录"

    return valid, payload, close_code, reason


# =============================================================================
# Refresh Token (用于 HttpOnly Cookie)
# =============================================================================

def create_refresh_token(sub: str) -> str:
    """生成 Refresh Token（长期有效，7 天）"""
    now = datetime.now(timezone.utc)
    expire = now + timedelta(days=7)
    
    payload = {
        "sub": sub,
        "exp": expire,
        "iat": now,
        "type": "refresh"
    }
    
    refresh_key = f"{settings.SECRET_KEY}_refresh_v1"
    return jwt.encode(payload, refresh_key, algorithm=settings.ALGORITHM)


def verify_refresh_token(token: str) -> dict:
    """验证 Refresh Token"""
    refresh_key = f"{settings.SECRET_KEY}_refresh_v1"
    
    try:
        payload = jwt.decode(token, refresh_key, algorithms=[settings.ALGORITHM])
        return payload
    except jwt.ExpiredSignatureError:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Refresh Token 已过期，请重新登录"
        )
    except JWTError:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Refresh Token 无效"
        )
