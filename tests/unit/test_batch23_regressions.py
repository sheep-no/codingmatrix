"""Regressions for batch 23: update slide count, title cleanup, font floor."""

from app.api.v1.aiGeneratorPptx import (
    _resolve_update_total_slides,
    _sanitize_update_title,
)
from app.api.v1.ppt_slide_renderer import _fit_editorial_text


def test_update_slide_count_honors_add_and_remove_page_prompts():
    assert _resolve_update_total_slides("在最后加一页总结", 4, 5, True) == 6
    assert _resolve_update_total_slides("新增两页案例", 4, 5, True) == 7
    assert _resolve_update_total_slides("删掉两页", 4, 5, True) == 3


def test_update_slide_count_honors_absolute_and_keeps_existing():
    assert _resolve_update_total_slides("改成 8 页", 4, 5, True) == 8
    assert _resolve_update_total_slides("调整配色即可", 4, 5, True) == 5
    assert _resolve_update_total_slides("调整配色即可", 4, 10, False) == 5


def test_update_title_rejects_prompt_sized_values():
    prompt = "已有 PPT 大纲内容：[" + "x" * 6000 + "] 返回完整的合并后 JSON 大纲"
    assert _sanitize_update_title(prompt) == "PPT"
    assert _sanitize_update_title(None, "x" * 200) == "PPT"
    assert _sanitize_update_title(" 旧标题 ", "备用") == "旧标题"


def test_editorial_text_never_shrinks_below_14pt():
    value, size = _fit_editorial_text("长" * 2000, width=1.0, height=0.5, size=18)
    assert size >= 14
    assert value.endswith("…")
