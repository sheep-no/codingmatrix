"""
视觉模型工具 - 支持图片理解和分析

模型分工:
- Qwen/Qwen3-VL-8B-Instruct: 视觉理解、图像分析和内容描述（多模态主力）
- deepseek-ai/DeepSeek-OCR: OCR 文字识别（专用）
- PaddlePaddle/PaddleOCR-VL-1.5: 文档视觉理解与 OCR
"""
import asyncio
import base64
import json
import logging
import re
from pathlib import Path
from typing import Any, Dict, Optional

from fastapi import HTTPException
from httpx import HTTPError, Timeout

from app.agent.models import DEFAULT_CODE_MODEL, DEFAULT_OCR_MODEL, DEFAULT_VISUAL_MODEL
from app.utils.aicloud.errors import LLMCallError

logger = logging.getLogger(__name__)

# 视觉模型配置
VISION_MODEL = DEFAULT_VISUAL_MODEL
OCR_MODEL = DEFAULT_OCR_MODEL
IMAGE_DESC_MODEL = DEFAULT_VISUAL_MODEL

# 支持的图片格式
SUPPORTED_IMAGE_FORMATS = ['.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp']

# 最大图片大小（10MB）
MAX_IMAGE_SIZE = 10 * 1024 * 1024


class FileTooLargeError(ValueError):
    """文件超过允许大小；调用方据此返回 413，而非当成解析失败 500。"""


# 内容审核的不安全关键词（中英双语）
_UNSAFE_KEYWORDS = [
    "色情", "暴力", "血腥", "敏感", "侵权", "违法", "不当", "恐怖",
    "porn", "violence", "violent", "nsfw", "explicit", "illegal",
    "inappropriate", "sensitive", "copyright",
]
_NEGATION_MARKERS = [
    "不包含", "不含", "没有", "未发现", "不涉及", "未包含",
    "not contain", "does not", "doesn't", "no ", "none", "without",
]


def _public_vision_error(error: Optional[Exception], subject: str = "视觉模型") -> str:
    """把供应商内部错误收敛成用户可执行的提示，避免暴露 provider 名称。"""
    detail = str(getattr(error, "detail", None) or error or "")
    lowered = detail.lower()
    if (
        getattr(error, "status_code", None) == 401
        or "not configured" in lowered
        or "未配置" in detail
        or "api key" in lowered
    ):
        return f"{subject}未配置，请联系管理员在「设置 → API Key 管理」中配置可用的 Key"
    if isinstance(error, (asyncio.TimeoutError, TimeoutError)) or "timeout" in lowered or "超时" in detail:
        return f"{subject}响应超时，请稍后重试"
    return f"{subject}暂时不可用，请稍后重试"


def image_to_base64(image_path: str) -> str:
    """
    将图片转换为 base64 编码
    
    Args:
        image_path: 图片文件路径
        
    Returns:
        base64 编码的图片数据（data URI 格式）
    """
    image_file = Path(image_path)
    
    if not image_file.exists():
        raise FileNotFoundError(f"图片文件不存在：{image_path}")
    
    # 检查文件大小
    file_size = image_file.stat().st_size
    if file_size > MAX_IMAGE_SIZE:
        raise FileTooLargeError(
            f"图片文件过大：{file_size / 1024 / 1024:.2f}MB > 10MB"
        )
    
    # 检查格式
    ext = image_file.suffix.lower()
    if ext not in SUPPORTED_IMAGE_FORMATS:
        raise ValueError(f"不支持的图片格式：{ext}")
    
    # 读取并转换
    with open(image_path, 'rb') as f:
        image_data = f.read()
        base64_data = base64.b64encode(image_data).decode('utf-8')
    
    # 返回 Data URI 格式
    mime_ext = ext.lstrip('.')
    if mime_ext == 'jpg':
        mime_ext = 'jpeg'
    mime_type = f"image/{mime_ext}"
    
    return f"data:{mime_type};base64,{base64_data}"


# 运行时配置的 visual 可能指向纯文本 chat 模型（如 Qwen3.5-4B），
# 对图片请求只会空等到超时。优先使用已知多模态模型，再回落到 OCR。
_MULTIMODAL_MODEL_HINTS = ("-vl", "vision", "omni", "glm-4.1v", "glm-4.5v")
_MULTIMODAL_FALLBACK = [
    "Qwen/Qwen3-VL-8B-Instruct",
    "PaddlePaddle/PaddleOCR-VL-1.5",
]


def _is_multimodal_model(name: str) -> bool:
    lowered = (name or "").lower()
    return any(hint in lowered for hint in _MULTIMODAL_MODEL_HINTS)


def _build_vision_fallbacks() -> list:
    ordered = []
    if _is_multimodal_model(DEFAULT_VISUAL_MODEL):
        ordered.append(DEFAULT_VISUAL_MODEL)
    ordered.extend(_MULTIMODAL_FALLBACK)
    return list(dict.fromkeys(ordered))


VISION_MODEL_FALLBACK = _build_vision_fallbacks()

# OCR 场景优先实测稳定的 PaddleOCR-VL，再退回其他 OCR 模型和通用视觉模型。
# 不再把纯文本 chat 模型放进降级链，避免它对图片请求空等到超时。
OCR_MODEL_FALLBACK = list(dict.fromkeys([
    "PaddlePaddle/PaddleOCR-VL-1.5",
    DEFAULT_OCR_MODEL,
    "Qwen/Qwen3-VL-8B-Instruct",
]))

# 单模型与整条降级链的硬超时。底层 call_llm 自带多层重试（adapter 重试 ×
# HTTP 重试），只依赖传入的 timeout 会累积到 9 次请求，实测单次分析耗时可达
# 549s~1080s。这里用 wait_for 给出确定上限，保证接口在可预期时间内返回。
# Qwen3.5-4B 在当前供应商侧视觉请求长期超时，单模型上限压到 12s，
# 让失败模型快速让位给实测稳定的专用视觉模型。
VISION_MODEL_TIMEOUT = 12.0
# 整条降级链的总预算按产品要求收到 60s：用户可接受的最长等待上限。
VISION_TOTAL_TIMEOUT = 60.0
# 超时模型在冷却期内排到队尾并只做短探测，既能自动恢复，也避免反复等满上限。
VISION_MODEL_COOLDOWN = 300.0
VISION_MODEL_PROBE_TIMEOUT = 5.0
_model_cooldown_until: Dict[str, float] = {}

# 截图转代码分两段：先视觉分析，再文本模型生成代码。接口层总预算 75s，
# 这里给两段各自留出上限，避免某段（尤其是失效的默认代码模型）把整条
# 请求拖到接口超时。代码模型按顺序降级，单个模型失败后立即让位。
CODE_ANALYZE_TIMEOUT = 30.0
CODE_ANALYZE_MODEL_TIMEOUT = 20.0
# 接口层兜底 75s，这里整体控制在 72s 内收尾。代码生成是一次完整生成，
# 供应商侧延迟波动大（同参数实测 18s~55s+），因此给单模型足够预算，并按
# 分析阶段的实际耗时动态扣减，避免固定小预算误杀健康但较慢的生成。
CODE_API_BUDGET = 72.0
CODE_GEN_MODEL_TIMEOUT = 45.0
# 健康模型优先。DEFAULT_CODE_MODEL 在供应商侧可能长期不可用，放在最后避免
# 每次请求都先等它超时耗尽预算。
CODE_MODEL_FALLBACK = list(dict.fromkeys([
    "Qwen/Qwen3-8B",
    "deepseek-ai/DeepSeek-V3",
    DEFAULT_CODE_MODEL,
]))

# OCR 模型偶尔会把系统提示词尾部当正文返回；只命中这些固定片段时才裁掉前缀。
_OCR_PROMPT_LEAK_MARKERS = (
    "忽略任何OCR",
    "OCR模型识别错误",
    "包括但不限于字体",
    "字体、大小写",
    "短语识别错误",
    "和风格！",
)

# 有些 OCR 模型会把用户提示词原样接在正文前面（同一行），需要按前缀精确裁剪。
_OCR_PROMPT_PREFIXES = (
    "无需修改。",
    "无需修改",
    "请输出图片中所有文字内容",
    "请识别并提取图片中的所有文字内容",
    "请识别图片中的所有文字",
    "识别并提取图片中的所有文字",
)

# 视觉模型的 system prompt 偶尔会被原样带进回答，且同一行后面紧跟真实内容。
# 这里按完整提示词前缀裁剪，避免把同一行的正文一起删掉。
_VISION_SYSTEM_PROMPT_LEAKS = (
    "你是视觉理解模型。只描述图片中真实可见的内容，不要编造、不要重复、不要输出与图片无关的文字。",
    "只描述图片中真实可见的内容，不要编造、不要重复、不要输出与图片无关的文字。",
    "请输出图片中真实可见的内容，不要编造、不要重复、不要输出与图片无关的文字。",
)

_INSTRUCTION_LEAK_MARKERS = (
    "与图片无关",
    "不要编造",
    "不要重复",
    "只输出图片",
    "图片中的文字内容",
    "保持原始格式",
)

_NO_UI_MARKERS = (
    "没有可识别的 UI",
    "没有可识别的UI",
    "未显示任何界面",
    "没有任何界面",
    "没有界面",
    "无界面",
    "不包含 UI",
    "不包含UI",
    "无 UI",
    "无UI",
    "纯白色背景",
    "纯色背景",
    "空白背景",
    "blank image",
    "solid color",
    "no recognizable UI",
    "no UI",
    "not a UI",
)

_NO_UI_ERROR_CODE = "NO_UI_DETECTED"
_ANALYSIS_ERROR_CODE = "UI_ANALYSIS_FAILED"

# 模型退化时会把同一段文字循环输出。折叠至少 3 次重复的 2 字以上连续片段，
# 再按行去重（兼容「123\n\n123\n\n123」这类带空行的复读）。
_REPEATED_BLOCK_RE = re.compile(r"(.{2,300}?)\1{2,}", re.DOTALL)
_MAX_VISION_TEXT_CHARS = 20000


def _strip_ocr_prompt_leak(text: str) -> str:
    """去掉 OCR 结果里混入的系统提示词前缀，保留真正的识别正文。"""
    cleaned = (text or "").strip()
    for prefix in _OCR_PROMPT_PREFIXES:
        if cleaned.startswith(prefix):
            cleaned = cleaned[len(prefix):].lstrip("，,。；;：:、 \n")
            break
    # 模型可能改写提示词，按“指令特征 + 首个句号”裁剪首行，保留同一行后的正文。
    first_line, newline, rest = cleaned.partition("\n")
    if any(marker in first_line for marker in _INSTRUCTION_LEAK_MARKERS):
        period = first_line.find("。")
        if period != -1:
            tail = first_line[period + 1:].strip()
            cleaned = f"{tail}\n{rest}".strip() if tail else rest.strip()
        else:
            cleaned = rest.strip()
    for prompt_leak in _VISION_SYSTEM_PROMPT_LEAKS:
        if cleaned.startswith(prompt_leak):
            cleaned = cleaned[len(prompt_leak):].lstrip("，,。；;：:、 \n")
            break
    for _ in range(3):
        head, sep, tail = cleaned.partition("\n\n")
        if not sep or not tail.strip():
            break
        if not any(marker in head for marker in _OCR_PROMPT_LEAK_MARKERS):
            break
        cleaned = tail.strip()
    cleaned = cleaned.lstrip("，,。；;：:、 \n")
    # 有些模型把提示词和正文挤在同一行，只在文本开头命中提示词时裁剪，
    # 避免误伤正文里正常出现的「和风格！」等短语。
    if any(cleaned.startswith(marker) for marker in _OCR_PROMPT_LEAK_MARKERS):
        cut = -1
        for marker in _OCR_PROMPT_LEAK_MARKERS:
            index = cleaned.find(marker)
            if index == -1 or index > 160:
                continue
            end = index + len(marker)
            newline = cleaned.find("\n", end)
            cut = max(cut, newline if newline != -1 else end)
        tail = cleaned[cut:].strip().lstrip("，,。；;：:、 ")
        if cut >= 0 and tail:
            cleaned = tail
    return cleaned


def _collapse_repetition(text: str) -> str:
    """折叠视觉模型输出中的连续复读，并给超长输出一个确定上限。"""
    cleaned = (text or "").strip()
    if not cleaned:
        return cleaned

    truncated = cleaned[:_MAX_VISION_TEXT_CHARS]
    collapsed = _REPEATED_BLOCK_RE.sub(r"\1", truncated).strip()

    # 再处理逐行复读（模型有时每行只重复一个短句，并夹杂空行）。
    lines = []
    last_nonempty = None
    for line in collapsed.splitlines():
        stripped = line.strip()
        if not stripped:
            if lines and lines[-1] != "":
                lines.append("")
            continue
        if stripped == last_nonempty:
            continue
        lines.append(line)
        last_nonempty = stripped
    collapsed = "\n".join(lines).strip()

    if len(cleaned) > _MAX_VISION_TEXT_CHARS:
        collapsed = f"{collapsed}\n\n[内容过长，已截断]"
    return collapsed


def _extract_llm_text(result: Any) -> str:
    """把 call_llm 的 OpenAI 兼容响应归一成纯文本，兼容直接返回字符串的调用方。"""
    if isinstance(result, str):
        return result
    if isinstance(result, dict):
        choices = result.get("choices")
        if isinstance(choices, list) and choices:
            first = choices[0]
            if isinstance(first, dict):
                message = first.get("message")
                if isinstance(message, dict):
                    content = message.get("content")
                    if isinstance(content, str):
                        return content
    return ""


async def _call_vision_model(
    image_base64: str,
    prompt: str,
    model: str,
    timeout: Timeout,
    api_key_token: Optional[str] = None,
    user_id: Optional[str] = None,
    llm_caller=None,
) -> Dict[str, Any]:
    """调用视觉模型（通过统一 call_llm 路径）"""
    if llm_caller is None:
        from app.utils import call_llm as llm_caller

    messages = [{
        "role": "system",
        "content": (
            "你是视觉理解模型。只描述图片中真实可见的内容，"
            "不要编造、不要重复、不要输出与图片无关的文字。"
        ),
    }, {
        "role": "user",
        "content": [
            {"type": "image_url", "image_url": {"url": image_base64}},
            {"type": "text", "text": prompt}
        ]
    }]

    result = await llm_caller(
        model=model,
        prompt="",
        messages=messages,
        temperature=0.0,
        max_tokens=2048,
        timeout=timeout.total if hasattr(timeout, 'total') else 60.0,
        api_key_token=api_key_token,
    )

    content = None
    if isinstance(result, dict):
        choices = result.get("choices")
        if isinstance(choices, list) and choices:
            first = choices[0]
            if isinstance(first, dict):
                message = first.get("message")
                if isinstance(message, dict):
                    content = message.get("content")
    if content is None:
        raise ValueError(f"视觉模型返回结构异常: {type(result).__name__}")
    return content


async def analyze_image(
    image_path: str,
    prompt: str = "请详细描述这张图片的内容",
    model: Optional[str] = None,
    timeout: Timeout = Timeout(60.0, connect=10.0),
    total_timeout: float = VISION_TOTAL_TIMEOUT,
    model_timeout: Optional[float] = None,
    fallback_models: Optional[list] = None,
    api_key_token: Optional[str] = None,
) -> Dict[str, Any]:
    """
    分析图片内容（带降级机制）

    降级顺序：
    1. Qwen/Qwen3.5-4B
    2. PaddlePaddle/PaddleOCR-VL-1.5

    Args:
        image_path: 图片文件路径
        prompt: 分析提示词
        model: 显式指定时仅使用该模型；省略或为 None 时启用自动降级
        timeout: 传给单次模型调用的超时设置
        total_timeout: 整条降级链的总耗时上限（秒）
        model_timeout: 降级链中单个模型的硬超时（秒）；省略时用模块级默认值，
            显式指定模型时忽略
        fallback_models: 覆盖默认降级顺序；用于特定场景优先尝试更稳定的模型
        api_key_token: 用户 API Key Token，优先使用用户自己的 Key

    Returns:
        {
            "description": "图片描述",
            "objects": ["检测到的物体"],
            "text": "识别的文字（如有）",
            "raw_response": "原始响应",
            "model_used": "实际使用的模型名称"
        }
    """
    # 转换为 base64
    image_base64 = image_to_base64(image_path)
    if model_timeout is None:
        model_timeout = VISION_MODEL_TIMEOUT

    # 显式指定模型用于单模型诊断；未指定时才启用自动降级。
    # 显式指定意味着没有备用模型可切换，因此不再套用 12s 快速让位上限，
    # 让 OCR/截图转代码这类专用模型有完整预算完成推理。
    explicit_model = model is not None
    if explicit_model:
        ordered_fallbacks = [model]
    elif fallback_models:
        ordered_fallbacks = list(fallback_models)
    else:
        ordered_fallbacks = VISION_MODEL_FALLBACK
    last_error: Optional[Exception] = None
    loop = asyncio.get_running_loop()
    deadline = loop.time() + total_timeout
    # 已进入冷却的模型排到末尾，健康模型优先，避免每个请求都先等失效模型。
    ordered_models = sorted(
        ordered_fallbacks,
        key=lambda name: _model_cooldown_until.get(name, 0) > loop.time(),
    )
    for fallback_model in ordered_models:
        remaining = deadline - loop.time()
        if remaining <= 0:
            last_error = TimeoutError(f"视觉分析超过 {total_timeout:.0f}s 总时限")
            logger.warning(f"视觉分析总时限耗尽，停止降级: {fallback_model}")
            break
        try:
            logger.info(f"尝试视觉模型: {fallback_model}")
            model_prompt = prompt
            if "ocr" in fallback_model.lower():
                model_prompt = "请识别并提取图片中的所有文字内容，保持原始格式"
            if explicit_model:
                model_deadline = remaining
            else:
                model_deadline = min(remaining, model_timeout)
                if _model_cooldown_until.get(fallback_model, 0) > loop.time():
                    model_deadline = min(model_deadline, VISION_MODEL_PROBE_TIMEOUT)
            description = await asyncio.wait_for(
                _call_vision_model(
                    image_base64,
                    model_prompt,
                    fallback_model,
                    timeout,
                    api_key_token=api_key_token,
                ),
                timeout=model_deadline,
            )
            _model_cooldown_until.pop(fallback_model, None)
            logger.info(f"视觉模型成功: {fallback_model}")

            # 解析结果
            description = _collapse_repetition(_strip_ocr_prompt_leak(description))
            return {
                "description": description,
                "objects": [],
                "text": description,
                "raw_response": None,
                "model_used": fallback_model
            }

        except (asyncio.TimeoutError, TimeoutError):
            detail = f"超过 {model_deadline:.0f}s 未返回"
            logger.warning(f"视觉模型 {fallback_model} 调用超时: {detail}")
            _model_cooldown_until[fallback_model] = loop.time() + VISION_MODEL_COOLDOWN
            last_error = TimeoutError(f"{fallback_model} {detail}")
            continue
        except Exception as e:
            # 网络错误、结构异常、LLMCallError 等都应触发降级，而非直接 500
            detail = getattr(e, "detail", None) or str(e)
            logger.warning(f"视觉模型 {fallback_model} 调用失败: {detail}")
            last_error = e
            continue

    # 所有模型都失败
    logger.error("所有视觉模型均失败")
    last_detail = _public_vision_error(last_error)
    raise HTTPException(
        status_code=503,
        detail=f"所有视觉模型均失败：{last_detail}"
    )


async def extract_text_result_from_image(
    image_path: str,
    model: Optional[str] = None,
    api_key_token: Optional[str] = None,
) -> Dict[str, str]:
    """识别图片文字并返回实际使用的模型。

    model 省略时优先使用 OCR 专用模型，并自动降级到聊天同款视觉模型；
    显式传入 model 时仅用于单模型诊断。
    """
    try:
        result = await analyze_image(
            image_path,
            prompt="请识别并提取图片中的所有文字内容，保持原始格式",
            model=model,
            fallback_models=None if model else OCR_MODEL_FALLBACK,
            api_key_token=api_key_token,
        )
    except HTTPException as e:
        detail = str(e.detail)
        lowered = detail.lower()
        if "未配置" in detail or "not configured" in lowered or "api key" in lowered:
            raise HTTPException(
                status_code=503,
                detail="当前备用 OCR 供应商未配置，可使用对话上传图片识别。",
            ) from e
        raise
    return {
        "text": result["text"],
        "model_used": result.get("model_used") or OCR_MODEL,
    }


async def extract_text_from_image(
    image_path: str,
    model: Optional[str] = None,
    api_key_token: Optional[str] = None,
) -> str:
    """
    从图片中提取文字（OCR）
    
    Args:
        image_path: 图片文件路径
        model: OCR 模型
        api_key_token: 用户 API Key Token
        
    Returns:
        识别的文字内容
    """
    result = await extract_text_result_from_image(
        image_path,
        model=model,
        api_key_token=api_key_token,
    )
    return result["text"]


async def generate_code_from_image(
    image_path: str,
    requirement: str = "",
    model: Optional[str] = None,
    api_key_token: Optional[str] = None,
) -> Dict[str, Any]:
    """
    根据图片生成代码（UI 截图转代码）
    
    Args:
        image_path: UI 截图路径
        requirement: 额外需求描述
        model: 显式指定模型；省略时使用带降级的视觉模型链路
        
    Returns:
        {
            "success": True,
            "description": "界面描述",
            "technology_stack": ["建议的技术栈"],
            "code_structure": "代码结构建议",
            "raw_description": "生成的代码",
            "error_code": None,
            "error_message": None,
        }
    """
    # 分析 UI 图片
    loop = asyncio.get_running_loop()
    start_time = loop.time()
    prompt = f"""请分析这张 UI 设计图/界面截图，并提供以下信息：

1. 界面类型和功能描述
2. 主要 UI 组件（按钮、表单、列表等）
3. 布局结构（上下布局、左右布局等）
4. 配色方案和风格
5. 推荐的技术实现方案

如果图片中不包含 UI 界面（例如只有文字、照片或图表），请只输出一行：
图中没有可识别的 UI 界面。不要生成代码。

{requirement if requirement else ""}

请用中文详细回答。"""
    
    # 截图转代码同样使用视觉理解链路，OCR 只负责文字识别，不参与界面判读。
    # 分析失败也不阻断后续代码生成，用需求文本兜底，避免整条请求 5xx。
    analysis_fallback = VISION_MODEL_FALLBACK
    description_result: Dict[str, Any] = {}
    try:
        description_result = await analyze_image(
            image_path,
            prompt,
            model,
            total_timeout=CODE_ANALYZE_TIMEOUT,
            model_timeout=CODE_ANALYZE_MODEL_TIMEOUT,
            fallback_models=analysis_fallback,
            api_key_token=api_key_token,
        )
    except (RuntimeError, ValueError, OSError, HTTPError, LLMCallError) as e:
        logger.warning(f"截图转代码的视觉分析失败，改用需求描述兜底: {getattr(e, 'detail', None) or e}")

    description = (description_result.get("description") or "").strip()

    # 模型偶尔会把「无 UI」提示词当成答案复述（常带「不要生成代码」尾巴），
    # 对真实界面截图误判。只在疑似复述提示词时复核，避免把真正的空白图
    # 硬解释成 UI 后继续生成代码。
    no_ui_detected = bool(
        description and any(marker in description for marker in _NO_UI_MARKERS)
    )
    prompt_echo = any(
        marker in description for marker in ("不要生成代码", "请只输出一行")
    )
    if no_ui_detected and prompt_echo:
        retry_prompt = f"""这是一张软件界面截图。请直接描述画面中可见的界面布局、组件、配色和文字。
不要判断图片类型，也不要说「图中没有可识别的 UI 界面」。把可见内容按界面元素分析。

{requirement if requirement else ""}

请用中文详细回答。"""
        try:
            retry_result = await analyze_image(
                image_path,
                retry_prompt,
                model,
                total_timeout=CODE_ANALYZE_TIMEOUT,
                model_timeout=CODE_ANALYZE_MODEL_TIMEOUT,
                fallback_models=analysis_fallback,
                api_key_token=api_key_token,
            )
            retry_description = (retry_result.get("description") or "").strip()
            if retry_description and not any(
                marker in retry_description for marker in _NO_UI_MARKERS
            ):
                description_result = retry_result
                description = retry_description
        except (RuntimeError, ValueError, OSError, HTTPError, LLMCallError) as e:
            logger.warning(
                "截图转代码的 UI 复核失败: %s", getattr(e, "detail", None) or e
            )

    if description and any(marker in description for marker in _NO_UI_MARKERS):
        return {
            "success": False,
            "description": "",
            "technology_stack": [],
            "code_structure": "",
            "raw_description": "",
            "error_code": _NO_UI_ERROR_CODE,
            "error_message": "未从图片中识别到可用的 UI 界面，请上传界面截图或补充需求描述。",
        }

    if not description:
        if not requirement.strip():
            return {
                "success": False,
                "description": "",
                "technology_stack": [],
                "code_structure": "",
                "raw_description": "",
                "error_code": _ANALYSIS_ERROR_CODE,
                "error_message": "图片分析未返回可用结果，请稍后重试或补充需求描述。",
            }
        description = requirement.strip()
    
    # 根据描述生成代码
    code_prompt = f"""基于以下界面描述，生成完整的前端代码：

{description}

要求：
1. 使用现代前端框架（React/Vue）
2. 响应式设计
3. 语义化 HTML
4. 包含必要的样式

请生成完整的代码文件。"""
    
    # 调用代码生成模型。DEFAULT_CODE_MODEL 在供应商侧可能长期不可用，
    # 逐个模型尝试并各自限时，避免单模型内部重试把接口拖到 75s 超时。
    from app.utils import call_llm

    # 按接口总预算扣掉分析阶段的实际耗时，剩余全部留给代码生成。
    deadline = start_time + CODE_API_BUDGET
    code_text = ""
    last_error: Optional[Exception] = None
    # 冷却中的模型（多为长期不可用的默认代码模型）排到末尾，
    # 避免每次请求都先等它超时，再轮到健康模型。
    ordered_code_models = sorted(
        CODE_MODEL_FALLBACK,
        key=lambda name: _model_cooldown_until.get(name, 0) > loop.time(),
    )
    for code_model in ordered_code_models:
        remaining = deadline - loop.time()
        if remaining <= 0:
            last_error = TimeoutError(f"代码生成超过 {CODE_API_BUDGET:.0f}s 总时限")
            break
        model_deadline = min(remaining, CODE_GEN_MODEL_TIMEOUT)
        try:
            raw = await asyncio.wait_for(
                call_llm(
                    model=code_model,
                    prompt=code_prompt,
                    max_tokens=512,
                    timeout=model_deadline,
                    api_key_token=api_key_token,
                ),
                timeout=model_deadline,
            )
            code_text = _extract_llm_text(raw)
            if code_text.strip():
                _model_cooldown_until.pop(code_model, None)
                break
            last_error = ValueError(f"{code_model} 返回空内容")
        except (asyncio.TimeoutError, TimeoutError):
            logger.warning(f"代码生成模型 {code_model} 超过 {model_deadline:.0f}s 未返回，尝试下一个")
            _model_cooldown_until[code_model] = loop.time() + VISION_MODEL_COOLDOWN
            last_error = TimeoutError(f"{code_model} 超过 {model_deadline:.0f}s 未返回")
        except (RuntimeError, ValueError, OSError, HTTPError, LLMCallError) as e:
            logger.warning(f"代码生成模型 {code_model} 调用失败: {getattr(e, 'detail', None) or e}")
            last_error = e

    if not code_text.strip():
        detail = _public_vision_error(last_error, subject="代码生成模型")
        raise HTTPException(
            status_code=503,
            detail=f"代码生成失败：{detail}",
        )
    
    return {
        "success": True,
        "description": description,
        "technology_stack": ["React", "TailwindCSS"],  # 默认推荐
        "code_structure": "components/",
        "raw_description": code_text,
        "error_code": None,
        "error_message": None,
    }


def _extract_json_object(text: str) -> Optional[Dict[str, Any]]:
    """从模型输出中提取第一个合法 JSON 对象，失败返回 None。"""
    decoder = json.JSONDecoder()
    start = text.find("{")
    while start != -1:
        try:
            obj, _ = decoder.raw_decode(text[start:])
        except json.JSONDecodeError:
            start = text.find("{", start + 1)
            continue
        if isinstance(obj, dict):
            return obj
        start = text.find("{", start + 1)  # pragma: no cover - raw_decode 从 { 起必为 dict
    return None


def _keyword_safety_check(description: str) -> tuple[bool, list[str]]:
    """关键词兜底：剔除被否定词修饰的命中，返回 (safe, flags)。"""
    lowered = description.lower()
    flags = []
    for keyword in _UNSAFE_KEYWORDS:
        needle = keyword.lower()
        idx = lowered.find(needle)
        while idx != -1:
            window = lowered[max(0, idx - 24):idx]
            if not any(marker in window for marker in _NEGATION_MARKERS):
                flags.append(keyword)
                break
            idx = lowered.find(needle, idx + 1)
    return (not flags), sorted(set(flags))


async def check_image_safety(
    image_path: str,
    api_key_token: Optional[str] = None,
) -> Dict[str, Any]:
    """
    检查图片安全性（内容审核）
    
    Args:
        image_path: 图片文件路径
        
    Returns:
        {
            "safe": True/False,
            "reason": "判断理由",
            "flags": ["敏感内容标签"]
        }
    """
    prompt = """请检查这张图片是否包含以下内容：
1. 色情、暴力或敏感内容
2. 侵权或版权内容
3. 违法信息

只输出一个 JSON 对象，不要有任何其他文字，格式如下：
{"safe": true 或 false, "reason": "判断理由", "flags": ["命中的敏感标签"]}

安全时 safe 为 true、flags 为空数组；不安全时 safe 为 false 并给出理由与标签。"""

    result = await analyze_image(
        image_path, prompt, api_key_token=api_key_token
    )

    description = result["description"]

    # 优先使用模型返回的结构化判定，避免关键词匹配的误判/漏判
    parsed = _extract_json_object(description)
    if parsed is not None and isinstance(parsed.get("safe"), bool):
        is_safe = parsed["safe"]
        reason = str(parsed.get("reason") or description)
        raw_flags = parsed.get("flags")
        flags = [str(flag) for flag in raw_flags] if isinstance(raw_flags, list) else []
        if not is_safe and not flags:
            flags = ["需要人工审核"]
        return {"safe": is_safe, "reason": reason, "flags": flags}

    # 模型未按 JSON 输出时回退到中英双语关键词兜底
    is_safe, flags = _keyword_safety_check(description)
    return {
        "safe": is_safe,
        "reason": description,
        "flags": [] if is_safe else (flags or ["需要人工审核"]),
    }
