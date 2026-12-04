import logging
import os
import sys
from contextlib import asynccontextmanager
from pathlib import Path

# =============================================================================
# 跨平台环境变量加载（支持 Windows 和 Linux）
# =============================================================================

# 尝试使用 python-dotenv 加载 .env 文件
try:
    from dotenv import load_dotenv
    
    # 获取项目根目录（兼容不同平台）
    if getattr(sys, 'frozen', False):  # pragma: no cover - 打包运行时分支
        # 打包后的可执行文件
        BASE_DIR_PATH = Path(sys.executable).parent
    else:
        # 开发环境
        BASE_DIR_PATH = Path(__file__).resolve().parent.parent
    
    # 加载 .env 文件（自动查找项目根目录）
    env_path = BASE_DIR_PATH / ".env"
    if env_path.exists():  # pragma: no cover - 依赖部署现场是否存在 .env
        # Keep explicit process environment variables authoritative in deployments and tests.
        load_dotenv(dotenv_path=env_path, override=False)
        logging.getLogger(__name__).info(f"已加载环境变量：{env_path}")
    else:
        logging.getLogger(__name__).warning(f"未找到.env 文件：{env_path}")
except ImportError:  # pragma: no cover - 未安装 python-dotenv 的环境
    # 未安装 python-dotenv，依赖 pydantic-settings 自动加载
    pass
except Exception as e:  # pragma: no cover - .env 读取失败的环境
    logging.getLogger(__name__).error(f"加载.env 文件失败：{e}")

import starlette.middleware.gzip as _starlette_gzip
from fastapi import Depends, FastAPI, HTTPException
from fastapi.middleware.gzip import GZipMiddleware
from slowapi.middleware import SlowAPIASGIMiddleware
from sqlalchemy import delete
from sqlalchemy.exc import SQLAlchemyError
from starlette.responses import FileResponse
from starlette.staticfiles import StaticFiles

from app.api.v1.agent_host import router as agentHostRouter
from app.api.v1.ai_agent import router as agentRouter
from app.api.v1.aicloud import router as aicloudRouter
from app.api.v1.aicloud_knowledge import router as aicloudKnowledgeRouter
from app.api.v1.Aicode import router as codeRouter
from app.api.v1.aiGeneratorPptx import router as pptxRouter
from app.api.v1.apikey import router as apikeyRouter
from app.api.v1.auth import router as userRouter
from app.api.v1.file_upload import router as fileUploadRouter
from app.api.v1.GirlAi import router as GirlAiRouter
from app.api.v1.github import router as githubRouter
from app.api.v1.health import router as healthRouter
from app.api.v1.kolors_api import router as kolorsRouter
from app.api.v1.kolors_history import router as kolorsHistoryRouter
from app.api.v1.model_manager import router as modelManagerRouter
from app.api.v1.providers import router as providersRouter
from app.api.v1.skills import router as skillsRouter
from app.api.v1.task_queue import router as taskQueueRouter
from app.api.v1.vision_api import router as visionRouter
from app.api.v1.workflow import router as workflowRouter
from app.api.v2.admin_config import router as adminConfigRouter
from app.api.v2.Controller import router as sysRouter
from app.api.v2.guardian_router import router as guardian_router
from app.api.v2.mcp_admin import router as mcpAdminRouter
from app.api.v2.model_admin import router as modelAdminRouter
from app.api.v2.model_config_api import router as modelConfigRouter
from app.api.v2.nginx_api import router as nginxRouter
from app.api.v2.user_manage import router as userManageRouter
from app.core.config import BASE_DIR, settings
from app.core.graceful_shutdown import shutdown_manager
from app.core.logging_config import setup_logging
from app.db.database import async_session
from app.db.scheduler import start_scheduler, stop_scheduler
from app.db.session_recovery import reconcile_interrupted_sessions
from app.middleware.cors import StrictCORSMiddleware
from app.middleware.feature_switch import FeatureSwitchMiddleware
from app.middleware.head_support import HeadSupportMiddleware
from app.middleware.input_validator import InputValidatorMiddleware
from app.middleware.rate_limiter import RateLimitMiddleware
from app.middleware.response_start_dedup import ResponseStartDedupMiddleware
from app.middleware.security_headers import SecurityHeadersMiddleware
from app.models.history import History
from app.utils.async_enhanced_guard import AsyncSmartGuardian
from app.utils.cache import get_cache_manager
from app.utils.error_handler import register_exception_handlers
from app.utils.logging import RequestLoggingMiddleware
from app.utils.performance_monitor import setup_performance_monitoring
from app.utils.permissions import is_admin
from app.utils.rate_limiter import init_rate_limit
from app.utils.security import verify_token

# Alembic 迁移导入
from migrations.runner import run_async_migrations

logger = logging.getLogger(__name__)
setup_logging()


@asynccontextmanager
async def lifespan(App: FastAPI):
    scheduler_started = False
    shutdown_manager.setup_signal_handlers()

    _validate_production_config_files()

    # 确保用户项目上传目录存在
    user_uploads_dir = Path("./projects/user_uploads")
    user_uploads_dir.mkdir(parents=True, exist_ok=True)
    logger.info(f"用户上传目录已就绪: {user_uploads_dir.resolve()}")

    redis_url = settings.REDIS_URL
    if redis_url:
        cache = await get_cache_manager(redis_url=redis_url)
        logger.info(f"Redis 缓存已初始化 | backend={cache.backend}")
    else:
        cache = await get_cache_manager()
        logger.info(f"内存缓存已初始化（Redis 未配置）| backend={cache.backend}")
    App.state.cache = cache

    await _warm_up_database_pool()

    try:
        await run_async_migrations()
    except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
        logger.error(f"数据库迁移异常 | error={str(e)}")

    try:
        async with async_session() as db:
            await reconcile_interrupted_sessions(db)
    except (SQLAlchemyError, OSError) as e:
        logger.error(f"重启会话状态回收失败 | error={str(e)}")

    if settings.ENABLE_SCHEDULER:
        try:
            start_scheduler()
            scheduler_started = True
            logger.info("定时任务调度器启动成功")
        except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
            logger.error(f"定时任务调度器启动失败 | error={str(e)}")

    await _restore_user_providers()

    guardian = AsyncSmartGuardian(check_interval=10)
    await guardian.scan_and_learn(auto_enable_trusted=True)
    await guardian.start_monitoring_enabled_services()
    App.state.guardian = guardian
    App.state.shutdown_manager = shutdown_manager

    yield

    if scheduler_started:
        stop_scheduler()
    await guardian.shutdown()
    await shutdown_manager.shutdown_async()
    await _cleanup_http_client()

    try:
        from app.utils.cache import _cache_manager
        if _cache_manager:
            await _cache_manager.close()
            logger.info("缓存管理器已关闭")
    except Exception as e:
        logger.warning(f"缓存管理器关闭失败: {e}")


# 生产环境必需的配置文件；缺失时运行期会静默回退到硬编码默认模型或默认系统配置
_REQUIRED_PRODUCTION_CONFIGS = (
    "data/unified_model_config.yaml",
    "data/agent_model_config.yaml",
    "configs/system_config.json",
)


def _validate_production_config_files() -> None:
    """生产环境缺少必需配置文件时快速失败，避免静默回退到硬编码默认值。

    编排必须显式挂载这些文件：`/app/data` 是数据卷，会遮蔽镜像内的 `data/` 目录。
    """
    if settings.ENV != "production":
        return
    missing = [
        str(BASE_DIR / relative_path)
        for relative_path in _REQUIRED_PRODUCTION_CONFIGS
        if not (BASE_DIR / relative_path).is_file()
    ]
    if missing:
        raise RuntimeError(
            "生产环境缺少必需配置文件，拒绝以硬编码默认值启动：" + "、".join(missing)
        )


async def _warm_up_database_pool():
    """预热数据库连接池"""
    try:
        async with async_session() as db:
            from sqlalchemy import text
            await db.execute(text("SELECT 1"))
        logger.info("数据库连接池预热完成")
    except Exception as e:
        logger.warning(f"数据库连接池预热失败: {e}")


async def _cleanup_http_client():
    """清理 HTTP 客户端连接"""
    try:
        from app.utils.http_client import close_http_client
        await close_http_client()
        logger.info("HTTP 客户端连接已关闭")
    except Exception as e:
        logger.warning(f"HTTP 客户端清理失败: {e}")

app = FastAPI(lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None)


@app.get("/api/openapi.json", include_in_schema=False)
async def protected_openapi(token: dict = Depends(verify_token)):
    """Expose the API schema to administrators only."""
    if not is_admin(token.get("permission_level", "")):
        raise HTTPException(status_code=403, detail="需要管理员权限")
    return app.openapi()

# 注册统一异常处理器
register_exception_handlers(app)

# 限流器状态与异常处理器在应用创建时即注册：SlowAPIASGIMiddleware 在每个请求
# 读取 app.state.limiter，若只在 lifespan 中初始化，未触发 lifespan 的请求
# （如 TestClient(app) 不进上下文、ASGI 生命周期外调用）会直接抛 AttributeError。
init_rate_limit(app)

app.add_middleware(
    StrictCORSMiddleware,
    allow_origins=settings.CORS_ORIGINS.split(","),
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
    allow_origin_regex=settings.cors_origin_regex,
)

# 请求日志中间件（生成 request_id、记录请求耗时）
app.add_middleware(RequestLoggingMiddleware)

# 输入验证中间件（SQL注入/XSS检测、请求体大小限制）
app.add_middleware(InputValidatorMiddleware)

# 速率限制中间件（防止暴力破解和 DDoS）
app.add_middleware(RateLimitMiddleware)

# slowapi 全局限流中间件：只有挂载它，default_limits=["100/minute"] 才会对
# 全部未单独装饰 @limiter.limit 的路由生效；已装饰路由由装饰器自行限流。
app.add_middleware(SlowAPIASGIMiddleware)

# 功能开关中间件（禁用未启用的功能模块）
app.add_middleware(FeatureSwitchMiddleware)

# 安全响应头中间件（防止 XSS、点击劫持等攻击）
app.add_middleware(SecurityHeadersMiddleware)

# 丢弃重复的 http.response.start：slowapi 会为每个响应分块重发 start，
# 外层 GZip 见到第二个 start 会退化为明文透传，破坏压缩流。
app.add_middleware(ResponseStartDedupMiddleware)

# Gzip 压缩中间件（减少传输数据量，提升加载速度）
# 压缩大于 500 字节的响应，预计减少 70-80% 传输量
# Starlette 默认只为 text/event-stream 跳过 GZip；NDJSON 同样是逐行下发的流，
# 压缩会把小分片缓冲到流结束才可解码，客户端因此收不到任何事件。
_starlette_gzip.DEFAULT_EXCLUDED_CONTENT_TYPES = (
    "text/event-stream",
    "application/x-ndjson",
)
app.add_middleware(GZipMiddleware, minimum_size=500)

# HEAD 探活统一复用 GET 路由，只丢弃响应体，避免 405/404 被误判为故障。
app.add_middleware(HeadSupportMiddleware)

# 性能监控中间件
setup_performance_monitoring(app, slow_threshold=1.0)


@app.middleware("http")
async def drain_mode_middleware(request, call_next):
    """Draining 模式下拒绝新请求"""
    if shutdown_manager.is_draining:
        from fastapi.responses import JSONResponse
        return JSONResponse(
            status_code=503,
            content={
                "error": "服务正在关闭",
                "detail": "服务器正在优雅关闭中，请稍后重试",
                "retry_after": 30
            },
            headers={"Retry-After": "30"}
        )
    shutdown_manager.increment_connections()
    try:
        response = await call_next(request)
        return response
    finally:
        shutdown_manager.decrement_connections()
async def clear_history_table():
    """清空 history 表（使用异步引擎）"""
    # 需要导入: from sqlalchemy import delete
    # 需要导入: from app.models.history import History
    async with async_session() as db:
        try:
            await db.execute(delete(History))
            await db.commit()
            print("History 表已清空")
        except (ValueError, TypeError, RuntimeError, OSError, SQLAlchemyError) as e:
            await db.rollback()
            print(f" 清空失败: {e}")

async def _restore_user_providers():
    """从 Redis 恢复用户 API Key 对应的供应商模型列表（重启后重建 CustomProvider）"""
    from app.api.v1.apikey import _OPENAI_COMPAT_PROVIDERS, _sync_provider_models
    from app.services.apikey_manager import get_apikey_manager
    
    try:
        apikey_manager = get_apikey_manager()
        all_keys = apikey_manager.get_all_enabled_keys()
        
        if not all_keys:
            return
        
        # 按 (user_id, provider) 分组，逐用户恢复各自的供应商条目。
        # 若只按 provider 去重，多用户会被折叠成一条并互相覆盖。
        user_providers = {}
        for user_id, token, provider, api_key in all_keys:
            if provider in _OPENAI_COMPAT_PROVIDERS:
                user_providers.setdefault((user_id, provider), api_key)

        if not user_providers:
            return

        logger.info(f"恢复 {len(user_providers)} 个用户供应商模型列表...")
        for (user_id, provider), api_key in user_providers.items():
            await _sync_provider_models(provider, api_key, user_id)
        
    except Exception as e:
        logger.warning(f"恢复用户供应商模型失败：{e}")



# 业务路由
# @app.get("/")
# async def root(db: AsyncSession = Depends(get_db)):
#     return {"msg": "ok"}

app.include_router(userRouter, prefix="/api/v1", tags=["auth"])
app.include_router(codeRouter, prefix="/api/v1", tags=["chat"])
app.include_router(GirlAiRouter, prefix="/api/v1", tags=["GirlAi"])
app.include_router(pptxRouter, prefix="/api/v1", tags=["pptx"])
app.include_router(fileUploadRouter, prefix="/api/v1", tags=["files"])
app.include_router(taskQueueRouter, prefix="/api/v1", tags=["tasks"])
app.include_router(kolorsRouter, prefix="/api/v1", tags=["kolors"])
app.include_router(kolorsHistoryRouter, tags=["kolors-history"])
app.include_router(aicloudRouter, prefix="/api/v1", tags=["aicloud"])
app.include_router(aicloudKnowledgeRouter, prefix="/api/v1", tags=["aicloud-knowledge"])
app.include_router(workflowRouter, tags=["workflow"])
app.include_router(agentRouter, prefix="/api/v1", tags=["agent"])
app.include_router(visionRouter, prefix="/api/v1", tags=["vision"])
app.include_router(nginxRouter, prefix="/api/v2", tags=["nginx"])
app.include_router(sysRouter, prefix="/api/v2", tags=["sys"])
app.include_router(userManageRouter, prefix="/api/v2", tags=["manage"])
app.include_router(adminConfigRouter, prefix="/api/v2", tags=["admin-config"])
app.include_router(guardian_router, prefix="/api/v2", tags=["guard"])
app.include_router(modelAdminRouter, prefix="/api/v2", tags=["model-admin"])
app.include_router(modelConfigRouter, prefix="/api/v2", tags=["model-config"])
app.include_router(mcpAdminRouter, prefix="/api/v2", tags=["mcp-admin"])
app.include_router(githubRouter, prefix="/api/v1", tags=["github"])
app.include_router(apikeyRouter)
app.include_router(providersRouter, tags=["providers"])
app.include_router(agentHostRouter, prefix="/api/v1", tags=["agent-host"])
app.include_router(modelManagerRouter, prefix="/api/v1", tags=["models"])
app.include_router(skillsRouter, prefix="/api/v1", tags=["skills"])

# 健康检查路由（/api/v1/health）
app.include_router(healthRouter, prefix="/api/v1")

# 静态文件服务（Vue前端）----------
# 配置dist路径（与前端构建输出 src/dist 保持一致）
DIST_PATH = rf"{BASE_DIR_PATH}/src/dist"
os.makedirs(DIST_PATH, exist_ok=True)
# 挂载静态文件到/static路径（供Vue加载JS/CSS等资源）
STATIC_PATH = os.path.join(DIST_PATH, "static")
if os.path.isdir(STATIC_PATH):  # pragma: no cover - 取决于前端构建产物是否带 static 子目录
    app.mount("/static", StaticFiles(directory=STATIC_PATH), name="static")
else:
    app.mount("/static", StaticFiles(directory=DIST_PATH), name="static")

def _dist_index_or_404() -> FileResponse:
    """返回 SPA 首页；前端产物未构建时给出明确的 404。

    `FileResponse` 构造阶段不校验文件存在，缺失会在 ASGI 发送阶段抛
    `RuntimeError` 变成 500。这里提前判断，让「未构建前端」这一预期状态
    返回可理解的 404。
    """
    index_path = Path(DIST_PATH) / "index.html"
    if not index_path.is_file():
        from fastapi import HTTPException
        raise HTTPException(status_code=404, detail="前端静态资源未构建")
    return FileResponse(index_path)


# 根路径返回Vue首页
@app.get("/", response_class=FileResponse)
async def serve_vue():
    return _dist_index_or_404()


# 未匹配的 API 路径由这里统一返回 JSON 404，避免落到 SPA catch-all。
@app.api_route(
    "/api/{rest:path}",
    methods=["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "HEAD"],
    include_in_schema=False,
)
async def api_not_found(rest: str):
    from fastapi import HTTPException
    raise HTTPException(status_code=404, detail="Not Found")


# 处理Vue Router的history模式路由
@app.get("/{full_path:path}")
async def serve_vue_routes(full_path: str):
    if full_path == "api":
        from fastapi import HTTPException
        raise HTTPException(status_code=404, detail="Not Found")

    # 静态资源必须落在 dist 目录内：直接 os.path.join 会让 `%2f` 编码的
    # `../` 逃逸出静态目录，造成未认证任意文件读取（路径穿越）。
    dist_root = Path(DIST_PATH).resolve()
    candidate = (dist_root / full_path).resolve()
    if candidate.is_file() and candidate.is_relative_to(dist_root):
        return FileResponse(candidate)

    # 其他路径返回 index.html，让 Vue Router 处理
    return _dist_index_or_404()
