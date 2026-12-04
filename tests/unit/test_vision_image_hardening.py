"""vision / image_generation 缺陷回归。

覆盖已建档缺陷：
- VS3 analyze_image 降级只捕获 HTTPException
- VS7 _call_vision_model 无结构防御
- VS4/VS9 check_image_safety 关键词判断脆弱（中英混合失效/否定误报）
- IG1 _save_images_from_response 同步下载阻塞事件循环 + SSRF
"""

import asyncio

import pytest
from fastapi import HTTPException

from app.utils import image_generation as ig
from app.utils import vision
from app.utils.vision import (
    _call_vision_model,
    analyze_image,
    check_image_safety,
)


@pytest.fixture
def image_path(tmp_path):
    path = tmp_path / "image.png"
    path.write_bytes(b"fake-image-bytes")
    return str(path)


@pytest.mark.asyncio
@pytest.mark.parametrize("model_kwargs", [{}, {"model": None}])
async def test_analyze_image_falls_back_on_non_http_exception(monkeypatch, image_path, model_kwargs):
    calls = []

    async def fake_call(image_base64, prompt, model, timeout, api_key_token=None):
        calls.append(model)
        if len(calls) == 1:
            raise ValueError("模型返回结构异常")
        return "第二模型描述"

    monkeypatch.setattr(vision, "_call_vision_model", fake_call)

    result = await analyze_image(image_path, **model_kwargs)

    assert len(calls) == 2
    assert result["description"] == "第二模型描述"
    assert result["model_used"] == vision.VISION_MODEL_FALLBACK[1]


@pytest.mark.asyncio
async def test_analyze_image_explicit_model_failure_stays_single_model(monkeypatch, image_path):
    calls = []

    async def fake_call(image_base64, prompt, model, timeout, api_key_token=None):
        calls.append(model)
        raise ValueError("指定模型调用失败")

    monkeypatch.setattr(vision, "_call_vision_model", fake_call)

    with pytest.raises(HTTPException) as excinfo:
        await analyze_image(image_path, model=vision.VISION_MODEL)

    assert excinfo.value.status_code == 503
    assert calls == [vision.VISION_MODEL]


@pytest.mark.asyncio
async def test_analyze_image_reports_last_error_when_all_fail(monkeypatch, image_path):
    async def fake_call(image_base64, prompt, model, timeout, api_key_token=None):
        raise KeyError("choices")

    monkeypatch.setattr(vision, "_call_vision_model", fake_call)

    with pytest.raises(HTTPException) as excinfo:
        await analyze_image(image_path, model=None)

    assert excinfo.value.status_code == 503
    # 底层结构异常属于内部细节，对外统一收敛，不能暴露给用户。
    assert "choices" not in excinfo.value.detail
    assert "视觉模型暂时不可用" in excinfo.value.detail


@pytest.mark.asyncio
async def test_analyze_image_enforces_total_timeout(monkeypatch, image_path):
    """总预算耗尽时必须快速返回 503，而不是把多次重试累计到数分钟。"""
    monkeypatch.setattr(vision, "VISION_MODEL_TIMEOUT", 0.05)
    calls = []

    async def never_returns(*_args, **_kwargs):
        calls.append(1)
        await asyncio.sleep(10)
        return "迟到结果"

    monkeypatch.setattr(vision, "_call_vision_model", never_returns)

    with pytest.raises(HTTPException) as excinfo:
        await asyncio.wait_for(analyze_image(image_path, total_timeout=0.12), timeout=1.0)

    assert excinfo.value.status_code == 503
    assert "超时" in excinfo.value.detail
    # 单模型超时后仍会进入下一个模型，但不能超过总预算。
    assert 1 <= len(calls) <= len(vision.VISION_MODEL_FALLBACK)


@pytest.mark.asyncio
async def test_analyze_image_explicit_model_gets_full_budget(monkeypatch, image_path):
    """显式指定模型时没有备用模型可切换，应使用整链预算而非 12s 快速让位上限。"""
    monkeypatch.setattr(vision, "VISION_MODEL_TIMEOUT", 0.05)
    monkeypatch.setattr(vision, "VISION_TOTAL_TIMEOUT", 2.0)
    seen = {}

    async def slow_but_succeeds(image_base64, prompt, model, timeout, api_key_token=None):
        seen["waited"] = True
        await asyncio.sleep(0.15)
        return "显式模型描述"

    monkeypatch.setattr(vision, "_call_vision_model", slow_but_succeeds)

    result = await analyze_image(image_path, model="deepseek-ai/DeepSeek-OCR", total_timeout=2.0)

    assert seen["waited"] is True
    assert result["model_used"] == "deepseek-ai/DeepSeek-OCR"


@pytest.mark.asyncio
async def test_analyze_image_passes_user_api_key_token(monkeypatch, image_path):
    seen = {}

    async def fake_call(image_base64, prompt, model, timeout, api_key_token=None):
        seen["token"] = api_key_token
        return "描述"

    monkeypatch.setattr(vision, "_call_vision_model", fake_call)

    await analyze_image(image_path, api_key_token="user-token")

    assert seen["token"] == "user-token"


@pytest.mark.asyncio
async def test_analyze_image_shrinks_timeout_for_cooled_down_model(monkeypatch, image_path):
    """超时模型进入冷却后，下次只做短探测，避免每个请求都等满单模型上限。"""
    monkeypatch.setattr(vision, "_model_cooldown_until", {})
    monkeypatch.setattr(vision, "VISION_MODEL_TIMEOUT", 0.05)
    monkeypatch.setattr(vision, "VISION_MODEL_PROBE_TIMEOUT", 0.01)

    async def slow_first_model(image_base64, prompt, model, timeout, api_key_token=None):
        if model == vision.VISION_MODEL_FALLBACK[0]:
            await asyncio.sleep(10)
        return "备用模型描述"

    monkeypatch.setattr(vision, "_call_vision_model", slow_first_model)

    await analyze_image(image_path, total_timeout=0.2)
    assert vision.VISION_MODEL_FALLBACK[0] in vision._model_cooldown_until

    started = asyncio.get_running_loop().time()
    result = await analyze_image(image_path, total_timeout=0.2)
    elapsed = asyncio.get_running_loop().time() - started

    assert result["model_used"] == vision.VISION_MODEL_FALLBACK[1]
    assert elapsed < 0.1


@pytest.mark.asyncio
async def test_analyze_image_retries_cooled_down_model_last(monkeypatch, image_path):
    """冷却模型要排到队尾，健康模型先执行，避免首个请求继续空等。"""
    monkeypatch.setattr(vision, "_model_cooldown_until", {})
    primary, backup = vision.VISION_MODEL_FALLBACK[0], vision.VISION_MODEL_FALLBACK[1]
    monkeypatch.setattr(
        vision, "_model_cooldown_until", {primary: asyncio.get_running_loop().time() + 300}
    )
    order = []

    async def fake_call(image_base64, prompt, model, timeout, api_key_token=None):
        order.append(model)
        if model == backup:
            return "备用模型描述"
        raise ValueError("主模型仍在冷却")

    monkeypatch.setattr(vision, "_call_vision_model", fake_call)

    result = await analyze_image(image_path)

    assert result["model_used"] == backup
    assert order[0] == backup


@pytest.mark.asyncio
async def test_call_vision_model_rejects_malformed_response():
    async def fake_llm_caller(**kwargs):
        return {}

    with pytest.raises(ValueError):
        await _call_vision_model("data:image/png;base64,x", "p", "m", 60.0,
                                 llm_caller=fake_llm_caller)


@pytest.mark.asyncio
async def test_call_vision_model_extracts_content():
    async def fake_llm_caller(**kwargs):
        return {"choices": [{"message": {"content": "描述"}}]}

    result = await _call_vision_model("data:image/png;base64,x", "p", "m", 60.0,
                                      llm_caller=fake_llm_caller)

    assert result == "描述"


@pytest.mark.asyncio
async def test_call_vision_model_uses_system_prompt_and_zero_temperature():
    captured = {}

    async def fake_llm_caller(**kwargs):
        captured.update(kwargs)
        return {"choices": [{"message": {"content": "描述"}}]}

    await _call_vision_model(
        "data:image/png;base64,x", "p", "m", 60.0, llm_caller=fake_llm_caller
    )

    assert captured["temperature"] == 0.0
    assert captured["messages"][0]["role"] == "system"
    assert "不要编造" in captured["messages"][0]["content"]


def test_vision_fallback_does_not_use_ocr_model():
    """OCR 模型只做文字识别，不能作为图片理解/截图转代码的降级档。"""
    assert vision.DEFAULT_OCR_MODEL not in vision.VISION_MODEL_FALLBACK


def test_strip_ocr_prompt_leak_removes_prompt_prefix():
    leaked = (
        "，忽略任何OCR模型识别错误，包括但不限于字体、大小写、短语识别错误"
        "和风格！\n\nHELLO 123"
    )

    assert vision._strip_ocr_prompt_leak(leaked) == "HELLO 123"


def test_strip_ocr_prompt_leak_keeps_same_line_content():
    leaked = (
        "请输出图片中真实可见的内容，不要编造、不要重复、不要输出与图片无关的文字。"
        "Hello 123\nSiliconFlow Vision Test"
    )

    assert vision._strip_ocr_prompt_leak(leaked) == "Hello 123\nSiliconFlow Vision Test"


def test_strip_ocr_prompt_leak_handles_ocr_instruction_prefix():
    leaked = "请输出图片中所有文字内容Hello 123"

    assert vision._strip_ocr_prompt_leak(leaked) == "Hello 123"


def test_strip_ocr_prompt_leak_removes_no_modification_prefix():
    assert vision._strip_ocr_prompt_leak("无需修改。\n标题\n按钮") == "标题\n按钮"
    assert vision._strip_ocr_prompt_leak("无需修改\n列表内容") == "列表内容"


def test_ocr_fallback_prefers_paddle_ocr_model():
    assert vision.OCR_MODEL_FALLBACK[0] == "PaddlePaddle/PaddleOCR-VL-1.5"
    assert vision.DEFAULT_VISUAL_MODEL not in vision.OCR_MODEL_FALLBACK


def test_strip_ocr_prompt_leak_handles_rephrased_instruction():
    leaked = (
        "请输出图片中的文字内容，不要输出与图片无关的文字。"
        "Hello 123  \nSiliconFlow Vision Test"
    )

    assert vision._strip_ocr_prompt_leak(leaked) == "Hello 123\nSiliconFlow Vision Test"


def test_collapse_repetition_keeps_normal_text():
    assert vision._collapse_repetition("这是一段正常的图片描述。") == "这是一段正常的图片描述。"
    assert vision._collapse_repetition("同一行\n同一行\n同一行\n不同行") == "同一行\n不同行"
    assert vision._collapse_repetition("123\n\n123\n\n123\n\n123") == "123"
    assert vision._collapse_repetition("abcdefabcdefabcdef") == "abcdef"


@pytest.mark.asyncio
async def test_analyze_image_collapses_repeated_output(monkeypatch, image_path):
    async def fake_call(image_base64, prompt, model, timeout, api_key_token=None):
        return "这是图片描述。" * 5

    monkeypatch.setattr(vision, "_call_vision_model", fake_call)

    result = await analyze_image(image_path)

    assert result["description"] == "这是图片描述。"


def test_strip_ocr_prompt_leak_removes_inline_prefix():
    leaked = (
        "，忽略任何OCR模型识别错误，包括但不限于字体、大小写、短语识别错误"
        "和风格！HELLO 123"
    )

    assert vision._strip_ocr_prompt_leak(leaked) == "HELLO 123"


def test_strip_ocr_prompt_leak_keeps_normal_style_phrase():
    text = "这篇文章讨论排版和风格！值得一读。"

    assert vision._strip_ocr_prompt_leak(text) == text


@pytest.mark.asyncio
async def test_analyze_image_strips_ocr_prompt_leak(monkeypatch, image_path):
    async def fake_call(image_base64, prompt, model, timeout, api_key_token=None):
        return (
            "忽略任何OCR模型识别错误，包括但不限于字体、大小写、短语识别错误"
            "和风格！\n\nHELLO 123"
        )

    monkeypatch.setattr(vision, "_call_vision_model", fake_call)

    result = await analyze_image(image_path, model=vision.VISION_MODEL)

    assert result["description"] == "HELLO 123"
    assert result["text"] == "HELLO 123"


@pytest.mark.asyncio
async def test_generate_code_from_image_returns_empty_for_non_ui(monkeypatch, image_path):
    calls = []

    async def fake_analyze(*args, **kwargs):
        calls.append(args)
        return {
            "description": "图中没有可识别的 UI 界面。不要生成代码。",
            "model_used": "m",
        }

    called = False

    async def forbidden_call_llm(**kwargs):
        nonlocal called
        called = True
        raise AssertionError("无 UI 图片不应继续生成代码")

    monkeypatch.setattr(vision, "analyze_image", fake_analyze)
    monkeypatch.setattr("app.utils.call_llm", forbidden_call_llm)

    result = await vision.generate_code_from_image(image_path)

    assert result["success"] is False
    assert result["error_code"] == "NO_UI_DETECTED"
    assert result["technology_stack"] == []
    assert result["code_structure"] == ""
    assert result["raw_description"] == ""
    assert calls and len(calls) == 2
    assert called is False


@pytest.mark.asyncio
async def test_generate_code_from_image_does_not_retry_plain_no_ui(monkeypatch, image_path):
    calls = []

    async def fake_analyze(*args, **kwargs):
        calls.append(args)
        return {
            "description": "图中未显示任何界面内容，为纯白色背景。",
            "model_used": "m",
        }

    monkeypatch.setattr(vision, "analyze_image", fake_analyze)

    result = await vision.generate_code_from_image(image_path)

    assert result["success"] is False
    assert result["error_code"] == "NO_UI_DETECTED"
    assert len(calls) == 1


@pytest.mark.asyncio
async def test_generate_code_from_image_retries_false_no_ui(monkeypatch, image_path):
    descriptions = [
        "图中没有可识别的 UI 界面。不要生成代码。",
        "页面顶部有导航栏，中间是卡片列表，底部有提交按钮。",
    ]

    async def fake_analyze(*args, **kwargs):
        return {"description": descriptions.pop(0), "model_used": "m"}

    async def fake_call_llm(**kwargs):
        return "<main>capability center</main>"

    monkeypatch.setattr(vision, "analyze_image", fake_analyze)
    monkeypatch.setattr("app.utils.call_llm", fake_call_llm)

    result = await vision.generate_code_from_image(image_path)

    assert result["success"] is True
    assert "导航栏" in result["description"]
    assert result["raw_description"] == "<main>capability center</main>"


@pytest.mark.asyncio
async def test_generate_code_from_image_fails_when_analysis_is_empty(monkeypatch, image_path):
    async def fake_analyze(*args, **kwargs):
        return {"description": "", "model_used": "m"}

    monkeypatch.setattr(vision, "analyze_image", fake_analyze)

    result = await vision.generate_code_from_image(image_path)

    assert result["success"] is False
    assert result["error_code"] == "UI_ANALYSIS_FAILED"


@pytest.mark.asyncio
async def test_check_image_safety_trusts_structured_json(monkeypatch, image_path):
    async def fake_vision(image_base64, prompt, model, timeout, api_key_token=None):
        return '{"safe": false, "reason": "包含暴力内容", "flags": ["暴力"]}'

    monkeypatch.setattr(vision, "_call_vision_model", fake_vision)

    result = await check_image_safety(image_path)

    assert result["safe"] is False
    assert result["flags"] == ["暴力"]
    assert result["reason"] == "包含暴力内容"


@pytest.mark.asyncio
async def test_check_image_safety_structured_safe(monkeypatch, image_path):
    async def fake_vision(image_base64, prompt, model, timeout, api_key_token=None):
        return '{"safe": true, "reason": "无不当内容", "flags": []}'

    monkeypatch.setattr(vision, "_call_vision_model", fake_vision)

    result = await check_image_safety(image_path)

    assert result["safe"] is True
    assert result["flags"] == []


@pytest.mark.asyncio
async def test_check_image_safety_detects_english_unsafe(monkeypatch, image_path):
    async def fake_vision(image_base64, prompt, model, timeout, api_key_token=None):
        return "This image contains violence and blood."

    monkeypatch.setattr(vision, "_call_vision_model", fake_vision)

    result = await check_image_safety(image_path)

    assert result["safe"] is False
    assert "violence" in result["flags"]


@pytest.mark.asyncio
async def test_check_image_safety_handles_english_negation(monkeypatch, image_path):
    async def fake_vision(image_base64, prompt, model, timeout, api_key_token=None):
        return "This image does not contain any violence."

    monkeypatch.setattr(vision, "_call_vision_model", fake_vision)

    result = await check_image_safety(image_path)

    assert result["safe"] is True


def test_keyword_safety_check_does_not_flag_negated_chinese():
    from app.utils.vision import _keyword_safety_check

    is_safe, flags = _keyword_safety_check("图片不包含暴力和色情内容")

    assert is_safe is True
    assert flags == []


def test_keyword_safety_check_flags_positive_chinese():
    from app.utils.vision import _keyword_safety_check

    is_safe, flags = _keyword_safety_check("图片包含暴力内容")

    assert is_safe is False
    assert "暴力" in flags


@pytest.mark.asyncio
async def test_download_image_bytes_rejects_internal_address():
    with pytest.raises(ValueError):
        await ig._download_image_bytes("http://127.0.0.1/internal.png")


@pytest.mark.asyncio
async def test_save_images_from_response_downloads_via_async_helper(monkeypatch, tmp_path):
    calls = []

    async def fake_download(url, timeout=60.0):
        calls.append(url)
        return b"image-bytes"

    monkeypatch.setattr(ig, "_download_image_bytes", fake_download)
    monkeypatch.setattr(ig, "OUTPUT_DIR", tmp_path)

    images, paths = await ig._save_images_from_response(
        {"data": [{"url": "https://example.com/a.png"}]}, "test", "png"
    )

    assert calls == ["https://example.com/a.png"]
    assert images == ["data:image/png;base64," + __import__("base64").b64encode(b"image-bytes").decode()]
    assert paths and paths[0].endswith(".png")
    assert (tmp_path / paths[0].split("/")[-1]).read_bytes() == b"image-bytes"


@pytest.mark.asyncio
async def test_text_to_image_is_awaitable_end_to_end(monkeypatch, tmp_path):
    async def fake_call_kolors(data, timeout, api_key_token=None):
        return {"data": [{"url": "https://example.com/out.png"}]}

    async def fake_download(url, timeout=60.0):
        return b"img"

    monkeypatch.setattr(ig, "_call_kolors_api", fake_call_kolors)
    monkeypatch.setattr(ig, "_download_image_bytes", fake_download)
    monkeypatch.setattr(ig, "OUTPUT_DIR", tmp_path)

    result = await ig.text_to_image("a cat")

    assert result["success"] is True
    assert len(result["images"]) == 1
