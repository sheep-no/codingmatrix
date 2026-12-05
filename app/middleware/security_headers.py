"""
安全响应头中间件
防止常见 Web 攻击 (XSS, Clickjacking, MIME sniffing 等)

纯 ASGI 实现，避免 BaseHTTPMiddleware 的 cancel scope 传播
"""


def _is_docs_path(path: str) -> bool:
    """是否为 API 文档页路径

    按路径段边界判定：/api/docsomething 这类前缀相同的业务路径不应命中
    文档页那组放宽的 CSP。
    """
    return (
        path == "/api/docs"
        or path.startswith("/api/docs/")
        or path == "/api/redoc"
        or path.startswith("/api/redoc/")
        or path == "/api/openapi.json"
    )


def _is_hashed_asset_path(path: str) -> bool:
    """Vite 构建产物带内容哈希，可长期强缓存。"""
    return path.startswith("/static/")


def _is_app_shell_path(path: str) -> bool:
    """SPA 入口 HTML 必须每次回源，避免旧壳引用已删除的 chunk。"""
    if path.startswith(("/api/", "/static/")):
        return False
    return "." not in path.rsplit("/", 1)[-1]


def _csp_for_path(path: str) -> str:
    """根据路径返回合适的 CSP 策略"""
    if _is_docs_path(path):
        # Swagger UI / ReDoc 依赖 CDN 资源与内联初始化脚本，这组策略只对文档页放开
        return (
            "default-src 'self'; "
            "script-src 'self' 'unsafe-inline' 'unsafe-eval' https://cdn.jsdelivr.net; "
            "style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; "
            "img-src 'self' data: https: blob:; "
            "font-src 'self' data: https://cdn.jsdelivr.net; "
            "connect-src 'self' https: wss: ws:; "
            "frame-ancestors 'none'; "
            "base-uri 'self'; "
            "form-action 'self'"
        )
    # 应用页面不放行 eval 和内联脚本：构建产物无内联脚本，画中画窗口改为加载
    # 同源 /pip-chat.js。style-src 仍需 'unsafe-inline'：index.html 的 skip-link
    # 内联样式、Vue :style 绑定和 Element Plus 运行期样式依赖它。
    return (
        "default-src 'self'; "
        "script-src 'self'; "
        "style-src 'self' 'unsafe-inline'; "
        "img-src 'self' data: https: blob:; "
        # 图片生成、上传预览用 URL.createObjectURL 渲染；PPT 成品 PDF 在 iframe 中预览
        "frame-src 'self' blob:; "
        "font-src 'self' data:; "
        "connect-src 'self' https: wss: ws:; "
        "object-src 'none'; "
        "frame-ancestors 'none'; "
        "base-uri 'self'; "
        "form-action 'self'"
    )


def _build_security_headers(path: str) -> list:
    """构造所有安全响应头 (ASGI bytes list)"""
    headers = [
        (b"content-security-policy", _csp_for_path(path).encode()),
        (b"x-content-type-options", b"nosniff"),
        (b"x-frame-options", b"DENY"),
        (b"x-xss-protection", b"1; mode=block"),
        (b"referrer-policy", b"strict-origin-when-cross-origin"),
        (b"permissions-policy", (
            b"accelerometer=(), "
            b"camera=(), "
            b"geolocation=(), "
            b"gyroscope=(), "
            b"magnetometer=(), "
            b"microphone=(), "
            b"payment=(), "
            b"usb=()"
        )),
        (b"x-permitted-cross-domain-policies", b"none"),
        (b"cross-origin-opener-policy", b"same-origin"),
        (b"strict-transport-security", b"max-age=31536000; includeSubDomains"),
    ]
    if path.startswith("/api/"):
        headers.append((b"cache-control", b"no-store, no-cache, must-revalidate, private"))
        headers.append((b"pragma", b"no-cache"))
        headers.append((b"expires", b"0"))
    elif _is_app_shell_path(path):
        headers.append((b"cache-control", b"no-cache, must-revalidate"))
    elif _is_hashed_asset_path(path):
        headers.append((b"cache-control", b"public, max-age=31536000, immutable"))
    if not _is_docs_path(path):
        headers.append((b"cross-origin-embedder-policy", b"require-corp"))
    return headers


class SecurityHeadersMiddleware:
    """添加安全响应头的中间件（纯 ASGI 实现）"""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        path = scope.get("path", "")
        sec_headers = _build_security_headers(path)
        sent = False

        async def send_wrapper(message):
            nonlocal sent
            if message["type"] == "http.response.start" and not sent:
                sent = True
                existing = list(message.get("headers", []))
                # 去除可能由下游重复设置的安全头
                sec_keys = {k for k, _ in sec_headers}
                existing = [(k, v) for k, v in existing if k not in sec_keys]
                message["headers"] = existing + sec_headers
            await send(message)

        await self.app(scope, receive, send_wrapper)
