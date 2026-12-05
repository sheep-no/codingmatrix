"""Resolve natural-language edit instructions into slide fields.

The targeted-edit endpoint used to store whatever the user typed into the
first empty field. An instruction such as "把本页标题改成「X」" therefore
ended up in ``key_message`` while ``title`` stayed unchanged. This module maps
such text to the field it actually targets and rejects instruction text that
would otherwise be persisted as slide content.
"""

import re
from typing import Any, Dict, Optional

from app.agent.models import DEFAULT_PPT_MODEL
from app.schema.ppt_outline import OutlineSlide
from app.utils import call_llm
from app.utils.json_parser import extract_json_from_llm

# Only field-edit verbs count as instructions; "把……转成……" in body copy is prose.
_INSTRUCTION_MARKER = re.compile(
    r"(标题|题目|主标题|核心结论|结论|正文|内容|演讲备注|备注|背景|字体|字号|颜色|布局)"
    r"[^。！？\n]{0,12}?(改成|改为|换成|替换为|修改为|调整为|设置为|变更为)"
)

_QUOTED = r"[「“\"'](?P<quoted>[^」”\"']+)[」”\"']"

_TITLE_RULES = (
    re.compile(r"(?:把|将)?[^。！？\n]{0,10}?标题[^。！？\n]{0,8}?(?:改成|改为|换成|替换为|修改为|调整为|设置为)\s*" + _QUOTED),
    re.compile(r"标题\s*[:：]\s*" + _QUOTED),
    re.compile(r"(?:把|将)?[^。！？\n]{0,10}?标题[^。！？\n]{0,8}?(?:改成|改为|换成|替换为|修改为|调整为|设置为)\s*(?P<quoted>[^\s。！？\n]+)"),
)

_FIELD_RULES = {
    "key_message": (
        re.compile(r"(?:把|将)?[^。！？\n]{0,10}?(?:核心结论|结论)[^。！？\n]{0,8}?(?:改成|改为|换成|替换为|修改为|调整为|设置为)\s*" + _QUOTED),
    ),
    "speaker_notes": (
        re.compile(r"(?:把|将)?[^。！？\n]{0,10}?(?:演讲备注|备注)[^。！？\n]{0,8}?(?:改成|改为|换成|替换为|修改为|调整为|设置为)\s*" + _QUOTED),
    ),
}

_APPEND_BLOCK = re.compile(
    r"(?:补充|补一条|补上|加上|增加|添加|再加)[^：:。！？\n]{0,10}[：:]\s*(?P<value>[^。！？\n]+)"
)


def looks_like_instruction(text: str) -> bool:
    """Return True when text is an edit request rather than final slide copy."""
    value = (text or "").strip()
    if not value or not _INSTRUCTION_MARKER.search(value):
        return False
    if re.match(r"^(请|把|将|修改|调整|更换|替换)", value):
        return True
    if len(value) > 200:
        return False
    return bool(re.search(r"(本页|该页|第[一二三四五六七八九十\d]+页|这一页)", value))


def _first_match(rules, instruction: str) -> Optional[str]:
    for rule in rules:
        match = rule.search(instruction)
        if match:
            value = (match.group("quoted") or "").strip()
            if value:
                return value
    return None


def _clauses(instruction: str) -> list[str]:
    return [part.strip() for part in re.split(r"[，,；;。\n]+", instruction) if part.strip()]


def _apply_deterministic(slide: OutlineSlide, instruction: str) -> Optional[OutlineSlide]:
    """Handle unambiguous field edits without an LLM call.

    Every clause must be understood; one unknown clause sends the whole
    instruction to the model so partial guesses never overwrite content.
    """
    updates: Dict[str, Any] = {}
    appended: list[str] = []
    clauses = _clauses(instruction)
    handled = 0
    for clause in clauses:
        matched = False
        title = _first_match(_TITLE_RULES, clause)
        if title:
            updates["title"] = title
            matched = True
        for field, rules in _FIELD_RULES.items():
            value = _first_match(rules, clause)
            if value:
                updates[field] = value
                matched = True
        block = _APPEND_BLOCK.search(clause)
        if block:
            value = block.group("value").strip()
            if value:
                appended.append(value)
                matched = True
        if matched:
            handled += 1
    if not handled or handled < len(clauses):
        return None
    if not updates:
        if not appended:
            return None
    data = slide.model_dump(mode="json")
    data.update(updates)
    if appended:
        blocks = list(data.get("content_blocks") or [])
        for value in appended[: max(0, 6 - len(blocks))]:
            blocks.append({"type": "text", "content": value, "metadata": {}})
        data["content_blocks"] = blocks
    return OutlineSlide.model_validate(data)


def _build_prompt(slide: OutlineSlide, instruction: str) -> str:
    return f"""你是 PPT 页面编辑助手。请根据修改指令，只改写受影响的字段。

当前页面 JSON：
{slide.model_dump_json()}

修改指令：
{instruction}

要求：
1. 只返回 JSON 对象，可包含 title、key_message、content_blocks、speaker_notes 中的若干字段。
2. content_blocks 必须保持原有 type 和 metadata，只改 content。
3. 字段值必须是最终展示内容，禁止保留「把…改成…」这类指令原文。
4. 指令未涉及的字段不要返回。
5. 不要输出解释或 Markdown 代码块。"""


def _response_content(response: Any) -> str:
    if isinstance(response, dict):
        choices = response.get("choices") or []
        if choices:
            return choices[0].get("message", {}).get("content", "") or ""
        return str(response)
    return str(response)


async def resolve_slide_instruction(
    slide: OutlineSlide,
    instruction: str,
    *,
    api_key_token: Optional[str] = None,
    model: str = DEFAULT_PPT_MODEL,
) -> OutlineSlide:
    """Return a slide with the instruction applied to the correct fields."""
    instruction = (instruction or "").strip()
    if not instruction:
        return slide

    deterministic = _apply_deterministic(slide, instruction)
    if deterministic is not None:
        return deterministic

    try:
        response = await call_llm(
            model=model or DEFAULT_PPT_MODEL,
            prompt=_build_prompt(slide, instruction),
            system_prompt="你只输出严格 JSON，字段值是可直接展示的最终文案。",
            temperature=0.2,
            max_tokens=2048,
            api_key_token=api_key_token,
        )
    except Exception as error:
        raise ValueError(
            "修改指令解析失败，请把要求写得更具体，例如「把标题改成 XXX」"
        ) from error
    payload = extract_json_from_llm(_response_content(response))
    if not isinstance(payload, dict):
        raise ValueError("修改指令解析失败，请把要求写得更具体，例如「把标题改成 XXX」")

    data = slide.model_dump(mode="json")
    before = dict(data)
    if isinstance(payload.get("title"), str) and payload["title"].strip():
        data["title"] = payload["title"].strip()
    if isinstance(payload.get("key_message"), str) and payload["key_message"].strip():
        data["key_message"] = payload["key_message"].strip()
    if isinstance(payload.get("speaker_notes"), str):
        data["speaker_notes"] = payload["speaker_notes"]
    blocks = payload.get("content_blocks")
    if isinstance(blocks, list) and blocks:
        originals = data.get("content_blocks") or []
        merged = []
        for index, block in enumerate(originals):
            content = None
            if index < len(blocks) and isinstance(blocks[index], dict):
                content = blocks[index].get("content")
            if isinstance(content, str):
                merged.append({**block, "content": content})
            else:
                merged.append(block)
        data["content_blocks"] = merged

    resolved = OutlineSlide.model_validate(data)
    if resolved.model_dump(mode="json") == before:
        raise ValueError("修改指令没有产生可保存的内容，请补充具体改法")
    return resolved


def ensure_final_content(slide: OutlineSlide) -> None:
    """Reject instructions that would be saved as visible slide copy."""
    offenders = [
        ("标题", slide.title),
        ("核心结论", slide.key_message),
        ("演讲备注", slide.speaker_notes),
    ]
    offenders.extend(
        (f"正文 {index + 1}", block.content)
        for index, block in enumerate(slide.content_blocks)
    )
    fields = [label for label, value in offenders if looks_like_instruction(value)]
    if fields:
        raise ValueError(
            "页面字段需要填写最终展示内容，修改要求请写在「修改指令」输入框中；"
            f"待修正字段：{'、'.join(fields)}"
        )
