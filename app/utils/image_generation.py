"""
Kolors 图像生成工具 - 支持文生图和图生图

模型：Kwai-Kolors/Kolors
功能：
- 文生图 (Text-to-Image)
- 图生图 (Image-to-Image)
- 图像编辑
"""
import asyncio
import base64
import json
import logging
import time
import uuid
from pathlib import Path
from typing import Any, Dict, List, Optional
from urllib.parse import urljoin

import httpx
from fastapi import HTTPException
from httpx import Timeout

from app.core.config import settings
from app.services.image_resource_service import generation_concurrency
from app.utils.url_safety import check_outbound_url

logger = logging.getLogger(__name__)

# Kolors 模型配置
KOLORS_MODEL = "Kwai-Kolors/Kolors"
KOLORS_BASE_URL = "https://api.siliconflow.cn/v1"

# 支持的输入/输出格式
SUPPORTED_FORMATS = ['.png', '.jpg', '.jpeg', '.webp']
MAX_IMAGE_SIZE = 10 * 1024 * 1024  # 10MB

# Kolors 对 num_inference_steps=50 返回 400，实际可用上限为 49。
KOLORS_MAX_INFERENCE_STEPS = 49

# 默认参数
DEFAULT_CONFIG = {
    "width": 1024,
    "height": 1024,
    "num_inferences": KOLORS_MAX_INFERENCE_STEPS,
    "guidance_scale": 7.5,
    "num_images": 1,
}

# 单张图片下载上限与重定向跳数
_MAX_DOWNLOAD_BYTES = 20 * 1024 * 1024
_MAX_DOWNLOAD_REDIRECTS = 3
_REDIRECT_STATUS = {301, 302, 303, 307, 308}

# 超过该体积的图片不再内联 base64，改为返回受鉴权保护的资源地址。
INLINE_IMAGE_MAX_BYTES = 200 * 1024
RESOURCE_URL_PREFIX = "/api/v1/kolors/resources/"

OUTPUT_DIR = Path("./generated_images")
OUTPUT_DIR.mkdir(exist_ok=True)

# 连接池（复用 HTTP 客户端）
_http_client: Optional[httpx.AsyncClient] = None
_http_client_lock = asyncio.Lock()


async def get_http_client() -> httpx.AsyncClient:
    """获取或创建共享的 HTTP 客户端（连接池复用，线程安全）"""
    global _http_client
    if _http_client is None or _http_client.is_closed:
        async with _http_client_lock:
            # 双重检查锁定
            if _http_client is not None and not _http_client.is_closed:
                return _http_client
            _http_client = httpx.AsyncClient(
                timeout=Timeout(120.0, connect=10.0),
                limits=httpx.Limits(max_keepalive_connections=5, max_connections=10)
            )
    return _http_client


async def close_http_client():
    """关闭 HTTP 客户端"""
    global _http_client
    if _http_client and not _http_client.is_closed:
        await _http_client.aclose()
        _http_client = None


async def _download_image_bytes(url: str, timeout: float = 60.0) -> bytes:
    """异步下载图片：逐跳校验目标地址，避免阻塞事件循环与 SSRF。"""
    client = await get_http_client()
    for _ in range(_MAX_DOWNLOAD_REDIRECTS + 1):
        error = check_outbound_url(url, fail_closed_on_dns_error=True)
        if error:
            raise ValueError(f"图片下载地址被拒绝: {error}")

        async with client.stream(
            "GET", url, timeout=timeout, follow_redirects=False
        ) as resp:
            if resp.status_code in _REDIRECT_STATUS:
                location = resp.headers.get("location")
                if not location:
                    raise ValueError("图片下载重定向缺少 Location")
                url = urljoin(url, location)
                continue

            resp.raise_for_status()

            chunks: List[bytes] = []
            size = 0
            async for chunk in resp.aiter_bytes():
                if size >= _MAX_DOWNLOAD_BYTES:
                    break
                keep = chunk[: _MAX_DOWNLOAD_BYTES - size]
                chunks.append(keep)
                size += len(keep)
            return b"".join(chunks)

    raise ValueError("图片下载重定向次数超过上限")


def _build_image_reference(img_path: Path, mime: str, encoded: str) -> str:
    """小图内联为 data URL，大图返回资源接口地址以控制响应体积。"""
    try:
        size = img_path.stat().st_size
    except OSError:
        size = 0
    if size > INLINE_IMAGE_MAX_BYTES:
        return f"{RESOURCE_URL_PREFIX}{img_path.name}"
    return f"data:image/{mime};base64,{encoded}"


async def _save_images_from_response(
    result: dict,
    prefix: str,
    output_format: str
) -> tuple[list[str], list[str]]:
    """
    从 API 响应中保存图片到本地
    支持两种格式：
    - b64_json: 直接解码保存
    - url: 下载后保存
    返回 (images_data_url_list, image_paths_list)
    images_data_url_list 包含 data:image/xxx;base64,... 格式，可直接用于 <img src>
    """
    images = []
    image_paths = []
    mime = "jpeg" if output_format in ("jpg", "jpeg") else output_format

    for image_data in result.get("data", []):
        b64_data = image_data.get("b64_json")
        url = image_data.get("url")

        timestamp = int(time.time())
        img_id = uuid.uuid4().hex[:8]
        img_filename = f"{prefix}_{timestamp}_{img_id}.{output_format}"
        img_path = OUTPUT_DIR / img_filename

        if b64_data:
            base64_to_image(b64_data, str(img_path))
            images.append(_build_image_reference(img_path, mime, b64_data))
            image_paths.append(str(img_path))
        elif url:
            try:
                content = await _download_image_bytes(url)
                img_path.write_bytes(content)
                b64_from_file = base64.b64encode(content).decode('utf-8')
                images.append(_build_image_reference(img_path, mime, b64_from_file))
                image_paths.append(str(img_path))
                logger.info(f"从 URL 下载图片成功: {url[:80]}...")
            except (httpx.HTTPError, OSError, RuntimeError, ValueError) as e:
                logger.error(f"从 URL 下载图片失败: {url[:80]}... | error: {e}")

    return images, image_paths


def image_to_base64(image_path: str) -> str:
    """将图片转换为 base64"""
    image_file = Path(image_path)
    
    if not image_file.exists():
        raise FileNotFoundError(f"图片文件不存在：{image_path}")
    
    file_size = image_file.stat().st_size
    if file_size > MAX_IMAGE_SIZE:
        raise ValueError(f"图片文件过大：{file_size / 1024 / 1024:.2f}MB > 10MB")
    
    ext = image_file.suffix.lower()
    if ext not in SUPPORTED_FORMATS:
        raise ValueError(f"不支持的图片格式：{ext}")
    
    with open(image_path, 'rb') as f:
        image_data = f.read()
        base64_data = base64.b64encode(image_data).decode('utf-8')
    
    mime_ext = ext.lstrip('.')
    if mime_ext == 'jpg':
        mime_ext = 'jpeg'
    mime_type = f"image/{mime_ext}"
    
    return f"data:{mime_type};base64,{base64_data}"


def base64_to_image(base64_data: str, output_path: str) -> str:
    """将 base64 数据保存为图片"""
    if base64_data.startswith('data:'):
        base64_data = base64_data.split(',')[1]
    
    image_data = base64.b64decode(base64_data)
    
    output_file = Path(output_path)
    output_file.parent.mkdir(parents=True, exist_ok=True)
    
    with open(output_file, 'wb') as f:
        f.write(image_data)
    
    return str(output_file)


async def text_to_image(
    prompt: str,
    negative_prompt: str = "",
    width: int = 1024,
    height: int = 1024,
    num_inferences: int = KOLORS_MAX_INFERENCE_STEPS,
    guidance_scale: float = 7.5,
    num_images: int = 1,
    output_format: str = "png",
    seed: Optional[int] = None,
    timeout: Timeout = Timeout(120.0, connect=10.0),
    api_key_token: str = None
) -> Dict[str, Any]:
    """
    文生图 - 根据文字描述生成图片

    Args:
        prompt: 提示词，描述想要生成的图像
        negative_prompt: 反向提示词，描述不想出现的内容
        width: 图像宽度 (512/768/1024/1280)
        height: 图像高度 (512/768/1024/1280)
        num_inferences: 推理步数 (20-49，默认 49)
        guidance_scale: 引导系数 (1-20，默认 7.5)
        num_images: 生成图片数量 (1-4)
        output_format: 输出格式 (png/jpg)
        seed: 随机种子（可复现结果）
        timeout: 超时设置

    Returns:
        {
            "success": True,
            "images": ["base64_data_1", ...],
            "paths": ["/path/to/image1.png", ...],
            "prompt": "原始 prompt",
            "config": {...}
        }
    """
    if not prompt or not prompt.strip():
        raise ValueError("prompt 不能为空")
    width = max(256, min(1280, width))
    height = max(256, min(1280, height))
    num_inferences = max(1, min(KOLORS_MAX_INFERENCE_STEPS, num_inferences))
    num_images = max(1, min(4, num_images))
    
    data = {
        "model": KOLORS_MODEL,
        "prompt": prompt,
        "negative_prompt": negative_prompt,
        "image_size": f"{width}x{height}",
        "num_inference_steps": num_inferences,
        "guidance_scale": guidance_scale,
        "batch_size": num_images,
        "response_format": "url"
    }
    if seed is not None:
        data["seed"] = seed

    logger.info(f"文生图请求 | prompt={prompt[:50]}... | size={width}x{height}")
    result = await _call_kolors_api(data, timeout, api_key_token=api_key_token)
    images, image_paths = await _save_images_from_response(result, "kolors", output_format)
    logger.info(f"文生图成功 | 生成 {len(images)} 张图片")

    return {
        "success": True,
        "images": images,
        "paths": image_paths,
        "prompt": prompt,
        "config": {
            "width": width, "height": height,
            "num_inferences": num_inferences,
            "guidance_scale": guidance_scale, "seed": seed
        }
    }


async def image_to_image(
    image_path: str,
    prompt: str,
    negative_prompt: str = "",
    strength: float = 0.75,
    width: Optional[int] = None,
    height: Optional[int] = None,
    num_inferences: int = KOLORS_MAX_INFERENCE_STEPS,
    guidance_scale: float = 7.5,
    num_images: int = 1,
    output_format: str = "png",
    seed: Optional[int] = None,
    timeout: Timeout = Timeout(120.0, connect=10.0),
    api_key_token: str = None
) -> Dict[str, Any]:
    """
    图生图 - 基于参考图生成新图片

    Args:
        image_path: 参考图片路径
        prompt: 提示词，描述想要的效果
        negative_prompt: 反向提示词
        strength: 重绘强度 (0-1，0.5-0.8 推荐)
        width: 输出宽度（默认与原图相同）
        height: 输出高度（默认与原图相同）
        num_inferences: 推理步数
        guidance_scale: 引导系数
        num_images: 生成数量
        output_format: 输出格式
        seed: 随机种子
        timeout: 超时设置

    Returns:
        {
            "success": True,
            "images": ["base64_data_1", ...],
            "paths": ["/path/to/image1.png", ...],
            "reference_image": "原图路径",
            "prompt": "原始 prompt"
        }
    """
    num_inferences = max(1, min(KOLORS_MAX_INFERENCE_STEPS, num_inferences))
    num_images = max(1, min(4, num_images))

    data = {
        "model": KOLORS_MODEL,
        "prompt": prompt,
        "negative_prompt": negative_prompt,
        "init_image": image_to_base64(image_path),
        "strength": strength,
        "num_inferences": num_inferences,
        "guidance_scale": guidance_scale,
        "num_images": num_images,
        "response_format": "url"
    }
    if width:
        data["width"] = width
    if height:
        data["height"] = height
    if seed is not None:
        data["seed"] = seed

    logger.info(f"图生图请求 | ref={image_path} | prompt={prompt[:50]}... | strength={strength}")
    result = await _call_kolors_api(data, timeout, api_key_token=api_key_token)
    images, image_paths = await _save_images_from_response(result, "kolors_img2img", output_format)
    logger.info(f"图生图成功 | 生成 {len(images)} 张图片")

    return {
        "success": True,
        "images": images,
        "paths": image_paths,
        "reference_image": image_path,
        "prompt": prompt,
        "config": {"strength": strength, "width": width, "height": height, "seed": seed}
    }


async def inpaint_image(
    image_path: str,
    mask_path: str,
    prompt: str,
    negative_prompt: str = "",
    strength: float = 0.75,
    num_inferences: int = KOLORS_MAX_INFERENCE_STEPS,
    guidance_scale: float = 7.5,
    output_format: str = "png",
    seed: Optional[int] = None,
    timeout: Timeout = Timeout(120.0, connect=10.0),
    api_key_token: str = None
) -> Dict[str, Any]:
    """
    图像修复/局部重绘 - 修改图像的指定区域

    Args:
        image_path: 原图路径
        mask_path: 掩码图路径（白色区域为重绘区域）
        prompt: 提示词
        negative_prompt: 反向提示词
        strength: 重绘强度
        num_inferences: 推理步数
        guidance_scale: 引导系数
        output_format: 输出格式
        seed: 随机种子
        timeout: 超时设置

    Returns:
        {
            "success": True,
            "images": [...],
            "paths": [...],
            "prompt": prompt
        }
    """
    num_inferences = max(1, min(KOLORS_MAX_INFERENCE_STEPS, num_inferences))

    data = {
        "model": KOLORS_MODEL,
        "prompt": prompt,
        "negative_prompt": negative_prompt,
        "init_image": image_to_base64(image_path),
        "mask_image": image_to_base64(mask_path),
        "strength": strength,
        "num_inferences": num_inferences,
        "guidance_scale": guidance_scale,
        "response_format": "url"
    }
    if seed is not None:
        data["seed"] = seed

    logger.info(f"图像修复请求 | image={image_path} | mask={mask_path}")
    result = await _call_kolors_api(data, timeout, api_key_token=api_key_token)
    images, image_paths = await _save_images_from_response(result, "kolors_inpaint", output_format)

    return {"success": True, "images": images, "paths": image_paths, "prompt": prompt}


def _resolve_kolors_api_key(api_key_token: Optional[str]) -> Optional[str]:
    """解析 Kolors 使用的 SiliconFlow Key。

    优先级：token 对应的用户 Key → 环境全局 Key → 当前请求用户已保存的
    SiliconFlow Key。最后一步与 embedding 的回退保持一致，避免用户在
    API Key 管理里配置了 Key、但文生图仍报未授权。
    """
    if api_key_token:
        from app.services.apikey_manager import get_apikey_manager

        try:
            user_key = get_apikey_manager().get_key_by_token(api_key_token)
            if user_key:
                return user_key
        except (RuntimeError, ValueError, KeyError, AttributeError, OSError) as e:
            logger.warning(f"获取用户 API Key 失败，尝试其他来源: {e}")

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


async def _call_kolors_api(data: dict, timeout: Timeout, api_key_token: str = None, max_retries: int = 3) -> dict:
    """Kolors API 调用公共逻辑（带重试机制和并发限制）"""
    started_at = time.time()
    async with generation_concurrency.global_slot():
        last_error = None
        
        for attempt in range(max_retries):
            try:
                api_key = _resolve_kolors_api_key(api_key_token)
                if not api_key:
                    # 空 Key 会拼出 "Bearer " 被 httpx 判为非法 header，最终包装成
                    # 502 误导为上游故障。这里前置成可操作的 400。
                    last_error = HTTPException(
                        status_code=400,
                        detail="图像生成需要有效授权，请先在设置中配置 SiliconFlow 接口密钥",
                    )
                    break
                
                headers = {
                    "Authorization": f"Bearer {api_key}",
                    "Content-Type": "application/json"
                }
                
                client = await get_http_client()
                response = await client.post(
                    f"{KOLORS_BASE_URL}/images/generations",
                    headers=headers, json=data
                )
                
                if response.status_code == 200:
                    await _record_image_health(True, started_at)
                    return response.json()
                
                error_msg = f"status={response.status_code} | {response.text}"
                logger.warning(f"Kolors API 调用失败 (尝试 {attempt + 1}/{max_retries}): {error_msg}")
                last_error = HTTPException(
                    status_code=response.status_code,
                    detail=_kolors_error_detail(response.status_code, response.text),
                )
                
                if response.status_code >= 500:
                    wait_time = (2 ** attempt) * 1.0
                    await asyncio.sleep(wait_time)
                else:
                    break
                    
            except httpx.TimeoutException as e:
                last_error = HTTPException(status_code=504, detail=f"图像生成超时：{str(e)}")
                logger.warning(f"Kolors API 超时 (尝试 {attempt + 1}/{max_retries}): {e}")
                wait_time = (2 ** attempt) * 1.0
                await asyncio.sleep(wait_time)
            except httpx.HTTPError as e:
                last_error = HTTPException(status_code=502, detail=f"图像生成网络错误：{str(e)}")
                logger.warning(f"Kolors API 网络错误 (尝试 {attempt + 1}/{max_retries}): {e}")
                wait_time = (2 ** attempt) * 1.0
                await asyncio.sleep(wait_time)
            except (ValueError, KeyError, TypeError, AttributeError, RuntimeError, OSError) as e:
                last_error = HTTPException(status_code=500, detail=f"图像生成失败：{str(e)}")
                logger.error(f"Kolors API 调用异常: {e}", exc_info=True)
                break
        
        final_error = last_error or HTTPException(status_code=500, detail="图像生成失败")
        await _record_image_health(False, started_at, str(getattr(final_error, "detail", final_error)))
        raise final_error


async def _record_image_health(success: bool, started_at: float, error: str = "") -> None:
    from app.utils.model_health import record_model_health

    await record_model_health(
        KOLORS_MODEL, success, (time.time() - started_at) * 1000, error
    )


def _kolors_error_detail(status_code: int, body: str) -> str:
    """把供应商错误转换成可操作提示，避免前端只看到笼统失败。"""
    message = ""
    try:
        payload = json.loads(body)
        if isinstance(payload, dict):
            message = str(payload.get("message") or "").strip()
    except (TypeError, ValueError):
        message = ""
    message = message[:200]

    if status_code == 400 and message:
        return f"图像生成参数无效：{message}"
    if status_code in (401, 403):
        return "图像生成授权无效，请检查 SiliconFlow 授权后重试"
    return "图像生成服务暂时不可用，请稍后重试"


# 快捷函数 - 常用场景

async def generate_avatar(prompt: str, style: str = "anime") -> Dict[str, Any]:
    """生成头像"""
    style_prompts = {
        "anime": "日系动漫风格，精美的头像插画，细节丰富",
        "realistic": "写实风格，高质量肖像摄影，专业打光",
        "pixel": "像素艺术风格，复古游戏风格",
        "chibi": "Q 版卡通风格，可爱形象",
    }
    
    full_prompt = f"{style_prompts.get(style, '')}, {prompt}, 高质量，精细细节"
    
    return await text_to_image(
        prompt=full_prompt,
        negative_prompt="丑陋，模糊，低质量，畸形的脸，多余的四肢",
        width=512,
        height=512,
        num_inferences=30,
        num_images=1
    )


async def generate_landscape(prompt: str, style: str = "realistic") -> Dict[str, Any]:
    """生成风景图"""
    style_prompts = {
        "realistic": "照片级真实感，专业摄影，",
        "oil_painting": "油画风格，艺术大师作品，",
        "watercolor": "水彩画风格，清新淡雅，",
        "digital_art": "数字艺术，概念图，",
    }
    
    full_prompt = f"{style_prompts.get(style, '')}{prompt}, 高质量，精美构图"
    
    return await text_to_image(
        prompt=full_prompt,
        negative_prompt="丑陋，模糊，低质量，构图混乱",
        width=1280,
        height=768,
        num_inferences=50
    )


async def generate_icon(prompt: str) -> Dict[str, Any]:
    """生成图标"""
    return await text_to_image(
        prompt=f"{prompt}, 扁平化图标设计，简洁现代，矢量风格",
        negative_prompt="照片，写实，复杂细节，渐变色",
        width=512,
        height=512,
        num_inferences=30,
        guidance_scale=9.0
    )
