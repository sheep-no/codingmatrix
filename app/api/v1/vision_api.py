"""
视觉模型 API - 图片理解、OCR、UI 转代码、内容审核
"""
import asyncio
import base64
import binascii
import logging
import tempfile
from pathlib import Path
from typing import Optional

from fastapi import APIRouter, Depends, Form, HTTPException, UploadFile
from fastapi import File as FastAPIFile
from pydantic import BaseModel, Field

from app.utils.security import verify_token
from app.utils.vision import (
    MAX_IMAGE_SIZE,
    SUPPORTED_IMAGE_FORMATS,
    analyze_image,
    check_image_safety,
    extract_text_result_from_image,
    generate_code_from_image,
)

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/vision", tags=["视觉模型"])

# 接口层兜底上限，比 utils.vision 的 60s 整链预算略宽，用于覆盖临时文件与解析开销。
# 底层 call_llm 自带多层重试，缺少这里会让单个请求被拖到数分钟。
VISION_API_TIMEOUT = 75.0


async def _run_with_deadline(awaitable, timeout: float = VISION_API_TIMEOUT):
    """在接口层再加一道硬超时，避免底层多层重试把请求拖到数分钟。"""
    try:
        return await asyncio.wait_for(awaitable, timeout=timeout)
    except (asyncio.TimeoutError, TimeoutError):
        raise HTTPException(
            status_code=504,
            detail=f"图片处理超过 {timeout:.0f}s 未完成，请稍后重试或更换图片。",
        )


# ==================== Request/Response Models ====================


class AnalyzeImageResponse(BaseModel):
    """图片分析响应"""
    description: str
    objects: list
    text: str
    model_used: str


class OCRResponse(BaseModel):
    """OCR 响应"""
    text: str
    model_used: str



class CodeFromImageResponse(BaseModel):
    """UI 截图转代码响应"""
    success: bool = True
    description: str = ""
    technology_stack: list = Field(default_factory=list)
    code_structure: str = ""
    raw_description: str = ""
    error_code: Optional[str] = None
    error_message: Optional[str] = None


class SafetyCheckResponse(BaseModel):
    """安全性检查响应"""
    safe: bool
    reason: str
    flags: list


# ==================== API Endpoints ====================

@router.post("/analyze", response_model=AnalyzeImageResponse)
async def api_analyze_image(
    file: Optional[UploadFile] = FastAPIFile(None),
    prompt: Optional[str] = Form("请详细描述这张图片的内容"),
    image_url: Optional[str] = Form(None),
    model: Optional[str] = Form(None),
    api_key_token: Optional[str] = Form(None),
    token: dict = Depends(verify_token),
):
    """
    分析图片内容

    multipart/form-data 字段：file 或 image_url（base64 data URI），
    以及可选的 prompt、model、api_key_token。

    视觉模型会自动降级，确保可用性。
    """
    if not file and not image_url:
        raise HTTPException(status_code=400, detail="请上传图片或提供 image_url")

    image_path = None
    try:
        if file:
            # 验证文件
            ext = Path(file.filename).suffix.lower() if file.filename else ""
            if ext not in SUPPORTED_IMAGE_FORMATS:
                raise HTTPException(
                    status_code=400,
                    detail=f"不支持的图片格式：{ext}，支持：{', '.join(SUPPORTED_IMAGE_FORMATS)}"
                )

            # 保存到临时文件
            with tempfile.NamedTemporaryFile(delete=False, suffix=ext) as tmp:
                content = await file.read()
                if len(content) > MAX_IMAGE_SIZE:
                    raise HTTPException(
                        status_code=400,
                        detail=f"图片文件过大：{len(content) / 1024 / 1024:.2f}MB > 10MB"
                    )
                tmp.write(content)
                tmp.flush()
                image_path = tmp.name
        else:
            # 处理 base64 或 URL
            if image_url.startswith("data:"):
                # base64 data URI
                if "," not in image_url:
                    raise HTTPException(status_code=400, detail="图片 data URI 缺少数据部分")
                header, encoded = image_url.split(",", 1)
                if len(encoded) > MAX_IMAGE_SIZE * 2:
                    raise HTTPException(
                        status_code=400,
                        detail="base64 图片数据过大"
                    )
                try:
                    image_data = base64.b64decode(encoded, validate=True)
                except (binascii.Error, ValueError):
                    raise HTTPException(status_code=400, detail="图片 base64 数据无效")
                if len(image_data) > MAX_IMAGE_SIZE:
                    raise HTTPException(
                        status_code=400,
                        detail=f"图片文件过大：{len(image_data) / 1024 / 1024:.2f}MB > 10MB"
                    )
                mime = header.split(":", 1)[1].split(";", 1)[0].strip().lower()
                ext_map = {"image/png": ".png", "image/jpeg": ".jpg", "image/gif": ".gif", "image/webp": ".webp"}
                ext = ext_map.get(mime, ".png")
                with tempfile.NamedTemporaryFile(delete=False, suffix=ext) as tmp:
                    tmp.write(image_data)
                    tmp.flush()
                    image_path = tmp.name
            else:
                raise HTTPException(status_code=400, detail="image_url 仅支持 base64 data URI 格式")

        # 调用视觉分析
        result = await _run_with_deadline(
            analyze_image(
                image_path,
                prompt=prompt,
                model=model,
                api_key_token=api_key_token,
            )
        )

        return AnalyzeImageResponse(
            description=result["description"],
            objects=result.get("objects", []),
            text=result.get("text", ""),
            model_used=result["model_used"],
        )

    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"图片分析失败: {e}", exc_info=True)
        raise HTTPException(status_code=500, detail="图片分析失败")
    finally:
        if image_path:
            try:
                Path(image_path).unlink(missing_ok=True)
            except Exception:
                pass


@router.post("/ocr", response_model=OCRResponse)
async def api_ocr(
    file: UploadFile = FastAPIFile(...),
    api_key_token: Optional[str] = Form(None),
    token: dict = Depends(verify_token),
):
    """
    OCR 文字识别

    从图片中提取所有文字内容，保持原始格式。
    """
    ext = Path(file.filename).suffix.lower() if file.filename else ""
    if ext not in SUPPORTED_IMAGE_FORMATS:
        raise HTTPException(
            status_code=400,
            detail=f"不支持的图片格式：{ext}"
        )

    image_path = None
    try:
        with tempfile.NamedTemporaryFile(delete=False, suffix=ext) as tmp:
            content = await file.read()
            if len(content) > MAX_IMAGE_SIZE:
                raise HTTPException(
                    status_code=400,
                    detail=f"图片文件过大：{len(content) / 1024 / 1024:.2f}MB > 10MB"
                )
            tmp.write(content)
            tmp.flush()
            image_path = tmp.name

        result = await _run_with_deadline(
            extract_text_result_from_image(image_path, api_key_token=api_key_token)
        )

        return OCRResponse(text=result["text"], model_used=result["model_used"])

    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"OCR 识别失败: {e}", exc_info=True)
        raise HTTPException(status_code=500, detail="OCR 识别失败")
    finally:
        if image_path:
            try:
                Path(image_path).unlink(missing_ok=True)
            except Exception:
                pass


@router.post("/code-from-image", response_model=CodeFromImageResponse)
async def api_code_from_image(
    file: UploadFile = FastAPIFile(...),
    requirement: str = Form(""),
    api_key_token: Optional[str] = Form(None),
    token: dict = Depends(verify_token),
):
    """
    UI 截图转代码

    根据 UI 设计图/截图生成前端代码建议。
    """
    ext = Path(file.filename).suffix.lower() if file.filename else ""
    if ext not in SUPPORTED_IMAGE_FORMATS:
        raise HTTPException(
            status_code=400,
            detail=f"不支持的图片格式：{ext}"
        )

    image_path = None
    try:
        with tempfile.NamedTemporaryFile(delete=False, suffix=ext) as tmp:
            content = await file.read()
            if len(content) > MAX_IMAGE_SIZE:
                raise HTTPException(
                    status_code=400,
                    detail=f"图片文件过大：{len(content) / 1024 / 1024:.2f}MB > 10MB"
                )
            tmp.write(content)
            tmp.flush()
            image_path = tmp.name

        result = await _run_with_deadline(
            generate_code_from_image(
                image_path,
                requirement=requirement,
                api_key_token=api_key_token,
            )
        )

        if result.get("error_code"):
            error_code = result["error_code"]
            raise HTTPException(
                status_code=503 if error_code == "UI_ANALYSIS_FAILED" else 422,
                detail=result.get("error_message") or "截图转代码失败",
            )

        return CodeFromImageResponse(
            success=result.get("success", True),
            description=result["description"],
            technology_stack=result["technology_stack"],
            code_structure=result["code_structure"],
            raw_description=result["raw_description"],
            error_code=result.get("error_code"),
            error_message=result.get("error_message"),
        )

    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"UI 转代码失败: {e}", exc_info=True)
        raise HTTPException(status_code=500, detail="UI 转代码失败")
    finally:
        if image_path:
            try:
                Path(image_path).unlink(missing_ok=True)
            except Exception:
                pass


@router.post("/check-safety", response_model=SafetyCheckResponse)
async def api_check_safety(
    file: UploadFile = FastAPIFile(...),
    api_key_token: Optional[str] = Form(None),
    token: dict = Depends(verify_token),
):
    """
    图片内容安全审核

    检测图片是否包含色情、暴力、侵权等不当内容。
    """
    ext = Path(file.filename).suffix.lower() if file.filename else ""
    if ext not in SUPPORTED_IMAGE_FORMATS:
        raise HTTPException(
            status_code=400,
            detail=f"不支持的图片格式：{ext}"
        )

    image_path = None
    try:
        with tempfile.NamedTemporaryFile(delete=False, suffix=ext) as tmp:
            content = await file.read()
            if len(content) > MAX_IMAGE_SIZE:
                raise HTTPException(
                    status_code=400,
                    detail=f"图片文件过大：{len(content) / 1024 / 1024:.2f}MB > 10MB"
                )
            tmp.write(content)
            tmp.flush()
            image_path = tmp.name

        result = await _run_with_deadline(
            check_image_safety(image_path, api_key_token=api_key_token)
        )

        return SafetyCheckResponse(
            safe=result["safe"],
            reason=result["reason"],
            flags=result["flags"],
        )

    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"安全审核失败: {e}", exc_info=True)
        raise HTTPException(status_code=500, detail="安全审核失败")
    finally:
        if image_path:
            try:
                Path(image_path).unlink(missing_ok=True)
            except Exception:
                pass
