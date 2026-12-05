import re
from typing import Any, List, Literal, Optional

from pydantic import BaseModel, Field, field_validator, model_validator

from app.agent.models import DEFAULT_REASONING_MODEL
from app.utils.aicloud.model_registry import MODEL_REGISTRY

# AI Code 可用模型（代码问答/生成/视觉理解）
ALLOWED_MODELS_LIST = [model.model_key for model in MODEL_REGISTRY.values()]


class FileAttachment(BaseModel):
    """文件附件"""
    file_id: Optional[int] = Field(None, description="已上传文件的 ID（优先使用，由后端解析真实路径）")
    server_path: Optional[str] = Field(None, description="服务器端文件路径（兼容旧调用）")
    name: Optional[str] = Field(None, description="文件名")
    type: Optional[str] = Field(None, description="MIME 类型")
    category: Optional[str] = Field("document", description="文件类别")

    @model_validator(mode="after")
    def _require_identifier(self):
        # 至少提供 file_id 或 server_path 之一，避免空附件被静默忽略
        if not self.file_id and not self.server_path:
            raise ValueError("file_id 与 server_path 至少提供一个")
        return self


class CodeRequest(BaseModel):
    """代码生成请求"""
    prompt: str = Field(..., min_length=1, description="代码生成需求描述")
    model: Optional[str] = Field(None, description="指定模型（不指定则自动选择）")
    stream: Optional[bool] = Field(False, description="是否流式输出")
    use_reasoning: Optional[bool] = Field(False, description="是否启用深度推理")
    conversation_id: Optional[int] = Field(None, description="会话 ID")
    api_key_token: Optional[str] = Field(None, description="用户 API Key Token（用于从 Redis 获取用户自定义 Key）")
    resume_id: Optional[str] = Field(None, description="中断响应的 resume_id，用于续写")

    # 联网搜索的配置
    search_mode: Literal["auto", "on", "off"] = Field("auto", description="联网模式")
    search_depth: Literal["shallow", "multi"] = Field("shallow", description="浅搜索一轮，多轮搜索最多两轮")
    enable_search: Optional[bool] = Field(None, description="旧版联网开关，映射为 on/off")
    search_count: Optional[int] = Field(5, ge=1, le=20, description="搜索结果数量")

    # 文件附件（前端上传后传 file_id，服务端解析路径并校验归属）
    files: Optional[List[FileAttachment]] = Field(None, description="文件附件列表")

    # 图片理解配置（UI 截图转代码等，兼容旧字段）
    enable_vision: Optional[bool] = Field(False, description="是否启用图片理解")
    image_path: Optional[str] = Field(None, description="已上传图片的路径（相对路径或文件 ID）")
    image_analysis_prompt: Optional[str] = Field("请分析这张 UI 设计图，说明界面类型，主要组件、布局结构和技术实现建议", description="图片分析提示词")


class ProjectRequest(BaseModel):
    """项目生成请求"""
    prompt: str


class FullstackRequest(BaseModel):
    """全栈项目请求"""
    requirement: str


class GenerateRequest(BaseModel):
    """项目生成请求（支持 Docker 配置）"""
    requirement: str = Field(..., description="项目需求描述（自然语言）")
    session_id: Optional[str] = Field(
        None, description="会话 ID（用于文件锁隔离；省略时由服务端生成）"
    )
    conversation_id: Optional[int] = Field(None, description="对话上下文 ID（可选，用于携带历史）")
    api_key_token: Optional[str] = Field(
        None, description="用户 API Key Token（用于从 Redis 获取用户自定义 Key）"
    )
    provider_id: Optional[str] = Field(
        None, description="动态供应商 ID（直接指定动态供应商调用）"
    )
    timeout_seconds: int = Field(
        default=300,
        ge=30,
        le=1800,
        description="同步生成的整体超时时间（秒）",
    )

    @field_validator("session_id")
    @classmethod
    def _validate_session_id(cls, value: Optional[str]) -> Optional[str]:
        # session_id 会用于命名项目目录，并在删除会话时拼进文件路径；
        # 必须拒绝路径分隔符与 .. 等遍历字符。
        if not value:
            return None
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", value or ""):
            raise ValueError("session_id 只能包含字母、数字、下划线和连字符，长度 1-128")
        return value

    # Agent 功能选项
    enable_review: bool = Field(default=True, description="是否启用代码审查")
    enable_validation: bool = Field(default=True, description="是否启用语法验证")
    enable_error_recovery: bool = Field(default=True, description="是否启用自动错误恢复")
    spec_first: bool = Field(default=True, description="是否启用 Spec-First 模式")
    dependency_graph: bool = Field(default=True, description="是否启用依赖图分层生成")

    # 验证配置
    enable_venv_validation: bool = Field(default=False, description="是否启用 venv 隔离验证（已废弃，请使用 Docker）")
    enable_docker_validation: bool = Field(default=True, description="是否启用 Docker 容器化验证")
    docker_network_enabled: bool = Field(default=False, description="Docker 容器是否启用网络（默认禁用，更安全）")
    docker_cpu_limit: float = Field(default=2.0, ge=0.5, le=8.0, description="Docker CPU 核心数限制")
    docker_memory_limit: str = Field(default="2g", description="Docker 内存限制")
    docker_timeout: int = Field(default=300, ge=60, le=1800, description="Docker 运行超时 (秒)")
    enable_security_scan: bool = Field(default=True, description="是否启用安全扫描")

    model: str = Field(default=DEFAULT_REASONING_MODEL, description="模型名称")
    max_thinking_tokens: int = Field(default=8192, description="最大思考 Token 数")
    max_output_tokens: int = Field(default=32768, description="最大输出 Token 数")
    temperature: float = Field(default=0.7, description="采样温度", ge=0.0, le=2.0)

    @field_validator('model')
    @classmethod
    def validate_model(cls, v):
        if v not in ALLOWED_MODELS_LIST:
            raise ValueError(f"model must be one of {ALLOWED_MODELS_LIST}, got '{v}'")
        return v


class GenerateResponse(BaseModel):
    """项目生成响应"""
    success: bool
    session_id: Optional[str] = None
    output_dir: str
    total_files_created: int
    steps: list
    validation: dict


class AgentConfig(BaseModel):
    """Agent 配置模型（支持 Docker 容器化验证）"""
    model: str = DEFAULT_REASONING_MODEL
    api_key_token: Optional[str] = None
    provider_id: Optional[str] = None
    max_thinking_tokens: int = 8192
    max_output_tokens: int = 128000
    temperature: float = 0.1
    timeout: float = 600.0
    stream: bool = False
    enable_validation: bool = True
    enable_runtime_validation: bool = False
    auto_install_deps: bool = True
    enable_venv_validation: bool = True

    # Docker 容器化验证配置
    enable_docker_validation: bool = True
    docker_network_enabled: bool = False
    docker_cpu_limit: float = 2.0
    docker_memory_limit: str = "2g"
    docker_timeout: int = 300
    enable_security_scan: bool = True

    shared_base_venv: Optional[str] = None
    max_concurrent_validations: int = 3
    allowed_packages: Optional[List[str]] = None
    validation_level: str = "strict"
    runtime_validation_timeout: int = 10

    ALLOWED_MODELS: List[str] = ALLOWED_MODELS_LIST

    @field_validator('model')
    @classmethod
    def validate_model(cls, v):
        if v not in ALLOWED_MODELS_LIST:
            raise ValueError(f"model must be one of {ALLOWED_MODELS_LIST}, got '{v}'")
        return v

    @field_validator('temperature')
    @classmethod
    def validate_temp(cls, v):
        return max(0.0, min(2.0, float(v)))

    @field_validator('validation_level')
    @classmethod
    def validate_validation_level(cls, v):
        allowed_levels = ["basic", "standard", "strict"]
        if v not in allowed_levels:
            raise ValueError(f"validation_level must be one of {allowed_levels}, got '{v}'")
        return v

    @field_validator('enable_docker_validation')
    @classmethod
    def validate_docker_enabled(cls, v):
        if v:
            try:
                import docker
                client = docker.from_env()
                client.ping()
            except Exception:
                return False
        return v


class ToolDefinition(BaseModel):
    """工具定义模型"""
    name: str
    func: Any
    description: str
    parameters: Any

    model_config = {"arbitrary_types_allowed": True}
