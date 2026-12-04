import re
from functools import lru_cache
from pathlib import Path
from typing import TYPE_CHECKING, Optional

from pydantic import Field, field_validator
from pydantic_settings import BaseSettings, SettingsConfigDict

BASE_DIR = Path(__file__).parent.parent.parent

if TYPE_CHECKING:  # 仅用于类型注解，避免在核心配置中引入运行时依赖
    from app.utils.aicloud.providers import ProviderRegistry

# 供应商注册表进程内缓存（CFG5）：只依赖 settings 中静态的 Key/Base URL
_provider_registry_cache: Optional["ProviderRegistry"] = None


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=".env",
        env_file_encoding="utf-8",
        extra="ignore"
    )

    ENV: str = "development"

    DATABASE_URL: str = f"sqlite+aiosqlite:///{BASE_DIR}/app.db"

    DB_ECHO: bool = False
    DB_POOL_SIZE: int = 5
    DB_MAX_OVERFLOW: int = 10
    DB_POOL_TIMEOUT: int = 10
    DB_POOL_RECYCLE: int = 1800

    REDIS_URL: str = ""
    # 用户 API Key 单独存放，避免与缓存共用 allkeys-lru 实例时被静默淘汰；
    # 留空则沿用 REDIS_URL，便于本地开发和单实例部署。
    APIKEY_REDIS_URL: str = ""
    # 部署提交号，由部署脚本注入；/health 暴露以便核对线上版本。
    GIT_COMMIT: str = ""
    ENABLE_SCHEDULER: bool = False
    # /health 的内存水位告警阈值，避免进程存活但即将 OOM 时仍回报 healthy。
    MEMORY_ALERT_PERCENT: float = 90.0
    MEMORY_CRITICAL_PERCENT: float = 95.0

    LOG_LEVEL: str = "INFO"
    LOG_RETENTION_DAYS: int = 30
    LOG_COMPRESS_OLD_LOGS: bool = True
    LOG_CLEANUP_SCHEDULE: str = "weekly"

    # PPT / Kolors 生成物保留天数，到期后由调度任务物理删除
    GENERATED_ASSET_RETENTION_DAYS: int = 30

    SECRET_KEY: str = ""
    # 供 Prometheus/Alertmanager 抓取和回调使用的长期令牌；留空时仅允许 JWT。
    METRICS_TOKEN: str = ""
    # 告警转发：IM Webhook（留空则不发）与 SMTP 邮件（主机留空则不发）
    ALERT_WEBHOOK_URL: str = ""
    ALERT_WEBHOOK_TYPE: str = "generic"
    ALERT_NOTIFY_MIN_SEVERITY: str = "warning"
    ALERT_SMTP_HOST: str = ""
    ALERT_SMTP_PORT: int = 587
    ALERT_SMTP_SECURITY: str = "starttls"
    ALERT_SMTP_USER: str = ""
    ALERT_SMTP_PASSWORD: str = ""
    ALERT_SMTP_FROM: str = ""
    ALERT_SMTP_TO: str = ""
    ACCESS_TOKEN_EXPIRE_MINUTES: int = 30
    ALGORITHM: str = "HS256"

    @field_validator("SECRET_KEY")
    @classmethod
    def validate_secret_key(cls, v, info):
        if not v:
            # 开发环境使用跨进程稳定的本地密钥，生产环境必须显式设置。
            # 以 pydantic 解析后的 ENV 为准：原实现读 os.getenv 会让「仅写 .env、
            # 不导出环境变量」的部署绕过生产校验（CFG1）。
            if info.data.get("ENV", "development") == "production":
                raise ValueError("生产环境必须设置 SECRET_KEY")
            return "development-only-secret-key-change-me"
        if len(v) < 16:
            raise ValueError("SECRET_KEY 长度不能小于 16 字符")
        return v

    @field_validator("METRICS_TOKEN")
    @classmethod
    def validate_metrics_token(cls, v):
        if v and len(v) < 16:
            raise ValueError("METRICS_TOKEN 长度不能小于 16 字符")
        return v

    @field_validator("ALERT_WEBHOOK_URL")
    @classmethod
    def validate_alert_webhook_url(cls, v):
        if v and not v.startswith(("http://", "https://")):
            raise ValueError("ALERT_WEBHOOK_URL 必须是 http(s) 地址")
        return v

    @field_validator("ALERT_WEBHOOK_TYPE")
    @classmethod
    def validate_alert_webhook_type(cls, v):
        allowed = {"generic", "feishu", "dingtalk", "wecom", "slack"}
        if v not in allowed:
            raise ValueError(f"ALERT_WEBHOOK_TYPE 必须是 {sorted(allowed)} 之一")
        return v

    @field_validator("ALERT_NOTIFY_MIN_SEVERITY")
    @classmethod
    def validate_alert_min_severity(cls, v):
        allowed = {"info", "warning", "critical"}
        if v not in allowed:
            raise ValueError(f"ALERT_NOTIFY_MIN_SEVERITY 必须是 {sorted(allowed)} 之一")
        return v

    @field_validator("ALERT_SMTP_PORT")
    @classmethod
    def validate_alert_smtp_port(cls, v):
        if not 1 <= v <= 65535:
            raise ValueError("ALERT_SMTP_PORT 必须在 1-65535 之间")
        return v

    @field_validator("ALERT_SMTP_SECURITY")
    @classmethod
    def validate_alert_smtp_security(cls, v):
        allowed = {"starttls", "ssl", "none"}
        if v not in allowed:
            raise ValueError(f"ALERT_SMTP_SECURITY 必须是 {sorted(allowed)} 之一")
        return v

    @field_validator("DB_POOL_SIZE")
    @classmethod
    def validate_db_pool_size(cls, v):
        if v < 1:
            raise ValueError("DB_POOL_SIZE 必须 >= 1")
        if v > 100:
            raise ValueError("DB_POOL_SIZE 不能超过 100")
        return v

    @field_validator("DB_MAX_OVERFLOW")
    @classmethod
    def validate_db_max_overflow(cls, v):
        if v < 0:
            raise ValueError("DB_MAX_OVERFLOW 必须 >= 0")
        return v

    @field_validator("GENERATED_ASSET_RETENTION_DAYS")
    @classmethod
    def validate_generated_asset_retention_days(cls, v):
        if v < 1:
            raise ValueError("GENERATED_ASSET_RETENTION_DAYS 必须 >= 1")
        return v

    SILICONFLOW_API_KEY: str = ""
    SILICONFLOW_BASE_URL: str = "https://api.siliconflow.cn/v1"

    # 多供应商支持
    DASHSCOPE_API_KEY: str = ""
    DASHSCOPE_BASE_URL: str = "https://dashscope.aliyuncs.com/compatible-mode/v1"
    
    ZHIPU_API_KEY: str = ""
    ZHIPU_BASE_URL: str = "https://open.bigmodel.cn/api/paas/v4"
    
    DEEPSEEK_API_KEY: str = ""
    DEEPSEEK_BASE_URL: str = "https://api.deepseek.com/v1"
    
    OPENAI_API_KEY: str = ""
    OPENAI_BASE_URL: str = "https://api.openai.com/v1"
    
    ANTHROPIC_API_KEY: str = ""
    ANTHROPIC_BASE_URL: str = "https://api.anthropic.com/v1"
    
    OLLAMA_BASE_URL: str = "http://localhost:11434"

    ALLOWED_HOSTS: str = "localhost,127.0.0.1,0.0.0.0"
    CORS_ORIGINS: str = "http://localhost:3000,http://127.0.0.1:3000"

    MAX_UPLOAD_SIZE_MB: int = 100
    MAX_ACTIVE_REQUESTS: int = 100

    WS_MAX_CONNECTIONS: int = 50

    GIRLAI_EMOTION_CONFIDENCE_THRESHOLD: float = Field(default=0.6, ge=0.0, le=1.0)
    GIRLAI_INTENT_CONFIDENCE_THRESHOLD: float = Field(default=0.6, ge=0.0, le=1.0)
    GIRLAI_CLASSIFICATION_TIMEOUT_SECONDS: float = Field(default=12.0, gt=0.0, le=60.0)
    GIRLAI_TURN_RESERVATION_TIMEOUT_SECONDS: float = Field(default=90.0, gt=0.0, le=600.0)

    # 项目生成会话限制（默认 2 = 允许 2 个并发会话，管理员可通过环境变量调整）
    MAX_PROJECT_SESSIONS_PER_USER: int = 2

    # ==================== Agent 行为配置（P1） ====================

    # Agent 自动修复最大重试次数
    MAX_RETRY_LOOPS: int = 3

    # 自动确认阈值（测试通过率 >= 此值时自动确认）
    AUTO_CONFIRM_THRESHOLD: float = 0.8

    # Agent 是否启用影响分析（修改类任务强制查依赖图谱）
    ENABLE_IMPACT_ANALYSIS: bool = True

    # Agent 是否启用多角度审查
    ENABLE_MULTI_REVIEW: bool = True

    # Agent 是否启用反面自查（修改后自动检查常见错误模式）
    ENABLE_ANTI_PATTERN_CHECK: bool = True

    # 代码沙箱配置（工程师可在生成后验证代码）
    ENABLE_CODE_SANDBOX: bool = True  # 是否启用代码沙箱
    SANDBOX_LANGUAGES: str = "python,javascript"  # 支持沙箱的语言，逗号分隔

    # Agent 是否启用关键词触发追问
    ENABLE_KEYWORD_TRIGGERS: bool = True

    # 依赖图谱路径
    DEPENDENCY_GRAPH_PATH: str = "data/dependency_graph.json"

    # 文件到测试映射路径
    FILE_TO_TEST_MAP_PATH: str = "configs/file_to_test_map.yaml"

    # 规格书模板路径
    SPEC_TEMPLATE_PATH: str = "configs/spec_template.yaml"

    # 关键词触发配置路径
    KEYWORD_TRIGGERS_PATH: str = "configs/keyword_triggers.yaml"

    # 常见错误模式库路径
    ANTI_PATTERNS_PATH: str = "configs/anti_patterns.yaml"

    # 审查清单路径
    REVIEW_CHECKLIST_PATH: str = "configs/review_checklist.yaml"

    @property
    def max_upload_size_mb(self) -> int:
        return self.MAX_UPLOAD_SIZE_MB

    @property
    def cors_origin_regex(self) -> Optional[str]:
        """由 ALLOWED_HOSTS 派生的 CORS origin 正则。

        锚定并转义：只匹配列出的主机本身（浏览器 Origin 形如 scheme://host[:port]），
        避免原 `"localhost|127.0.0.1|0.0.0.0"` 经 re.search 造成的子串误放行
        （如 https://localhost.evil.com）与未转义点号（CFG4）。
        """
        hosts = [host.strip() for host in self.ALLOWED_HOSTS.split(",") if host.strip()]
        if not hosts:
            return None
        alternatives = "|".join(re.escape(host) for host in hosts)
        return rf"^(?:https?://)?(?:{alternatives})(?::\d+)?$"
    
    def get_provider_registry(self) -> "ProviderRegistry":
        """从配置构建供应商注册表（进程内复用）。

        注册表只依赖 settings 中静态的 API Key / Base URL，而 settings 是
        `lru_cache` 单例，因此可安全缓存；原实现每次调用新建一份，`llm_caller`
        的 4 个消费点各建一份（CFG5）。
        """
        global _provider_registry_cache
        if _provider_registry_cache is not None:
            return _provider_registry_cache

        from app.utils.aicloud.providers import ModelProvider, ProviderConfig, ProviderRegistry
        
        registry = ProviderRegistry()
        
        provider_configs = [
            (ModelProvider.SILICONFLOW, self.SILICONFLOW_API_KEY, self.SILICONFLOW_BASE_URL),
            (ModelProvider.DASHSCOPE, self.DASHSCOPE_API_KEY, self.DASHSCOPE_BASE_URL),
            (ModelProvider.ZHIPU, self.ZHIPU_API_KEY, self.ZHIPU_BASE_URL),
            (ModelProvider.DEEPSEEK, self.DEEPSEEK_API_KEY, self.DEEPSEEK_BASE_URL),
            (ModelProvider.OPENAI, self.OPENAI_API_KEY, self.OPENAI_BASE_URL),
            (ModelProvider.ANTHROPIC, self.ANTHROPIC_API_KEY, self.ANTHROPIC_BASE_URL),
            (ModelProvider.OLLAMA, "", self.OLLAMA_BASE_URL),
        ]
        
        for provider, api_key, base_url in provider_configs:
            config = ProviderConfig(
                provider=provider,
                api_key=api_key,
                base_url=base_url,
            )
            registry.register(config)

        _provider_registry_cache = registry
        return _provider_registry_cache


@lru_cache()
def get_settings() -> Settings:
    return Settings()


settings = get_settings()
