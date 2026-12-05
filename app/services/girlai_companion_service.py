"""Pure parsing and normalization helpers for structured GirlAI turns."""

import json
import logging
import re
from typing import Any, Mapping, Optional

from app.schema.girl_companion import CompanionTurn
from app.services.girlai_companion_classifier import normalize_emotion, normalize_intent

logger = logging.getLogger(__name__)

_JSON_FENCE_RE = re.compile(r"^```(?:json)?\s*(.*?)\s*```$", re.IGNORECASE | re.DOTALL)
_THINK_BLOCK_RE = re.compile(r"<think>.*?</think>\s*", re.IGNORECASE | re.DOTALL)
_REASONING_MARKERS = (
    "分析用户输入",
    "我需要：",
    "输出必须是JSON",
    "assistant_text 示例",
    "现在，emotion",
)
_INTERNAL_SCHEMA_RE = re.compile(
    r'(?i)(?:"(?:assistant_text|emotion|intensity|confidence|intent|memory_candidates|schema_version)"\s*:'
    r'|\b(?:intensity|confidence)\s*:\s*-?\d'
    r'|\bintent\s*:\s*\{)'
)

# 模型偶尔会把系统提示里的结构示例当成回复原样输出，这些占位串必须拦截。
_PLACEHOLDER_TEXT = "给用户的回复"


def _response_content(response: Mapping[str, Any]) -> str:
    try:
        content = response["choices"][0]["message"]["content"]
    except (KeyError, IndexError, TypeError) as error:
        raise ValueError("AI 服务返回了无效响应") from error
    if not isinstance(content, str) or not content.strip():
        raise ValueError("AI 服务返回了空响应")
    return content.strip()


def _parse_json_content(content: str) -> Optional[dict[str, Any]]:
    candidate = _THINK_BLOCK_RE.sub("", content).strip()
    fenced = _JSON_FENCE_RE.match(candidate)
    if fenced:
        candidate = fenced.group(1).strip()
    try:
        parsed = json.loads(candidate)
    except json.JSONDecodeError:
        decoder = json.JSONDecoder()
        for index, character in enumerate(candidate):
            if character != "{":
                continue
            try:
                parsed, _ = decoder.raw_decode(candidate[index:])
            except json.JSONDecodeError:
                continue
            if isinstance(parsed, dict):
                return parsed
        return None
    return parsed if isinstance(parsed, dict) else None


def _fallback_apology(character_name: str) -> str:
    return f"{character_name}刚才走神了，再说一遍好吗？"


def _looks_like_internal_schema(text: str) -> bool:
    """识别泄漏到用户可见字段中的内部 JSON schema 片段。"""
    return bool(_INTERNAL_SCHEMA_RE.search(text or ""))


def _text_candidate(value: Any) -> Optional[str]:
    if isinstance(value, str) and value.strip():
        return value
    if isinstance(value, Mapping):
        for key in ("text", "content", "message", "value", "reply"):
            nested = value.get(key)
            if isinstance(nested, str) and nested.strip():
                return nested
    return None


def _safe_fallback_text(content: str, character_name: str) -> str:
    cleaned = _THINK_BLOCK_RE.sub("", content).strip()
    if (
        cleaned
        and not any(marker in cleaned for marker in _REASONING_MARKERS)
        and _PLACEHOLDER_TEXT not in cleaned
        and not _looks_like_internal_schema(cleaned)
    ):
        return cleaned
    return _fallback_apology(character_name)


def is_fallback_reply(text: str, character_name: str = "虚拟姬") -> bool:
    """判断文本是否为「生成失败」的统一兜底回复，供调用方决定是否重试。"""
    return (text or "").strip() == _fallback_apology(character_name)


def parse_companion_turn(
    response: Mapping[str, Any],
    character_name: str = "虚拟姬",
    *,
    model: Optional[str] = None,
) -> CompanionTurn:
    """Parse provider output and return a safe structured turn.

    Plain text remains a valid degraded response so provider formatting errors do
    not break the primary conversation path.
    """
    content = _response_content(response)
    payload = _parse_json_content(content)
    usage = response.get("usage") or {}
    tokens = usage.get("total_tokens") or 0

    if payload is None:
        fallback_text = _safe_fallback_text(content, character_name)
        fallback_used = is_fallback_reply(fallback_text, character_name)
        degraded = ["structured_output", "emotion", "intent"]
        if fallback_used:
            degraded.append("fallback_reply")
        return CompanionTurn(
            assistant_text=fallback_text,
            degraded_capabilities=degraded,
            model_context={
                "current_model": model,
                "calls": 1,
                "fallback_used": fallback_used,
            },
        )

    assistant_text = _text_candidate(payload.get("assistant_text"))
    if not assistant_text:
        for key in ("message", "reply", "text", "content"):
            assistant_text = _text_candidate(payload.get(key))
            if assistant_text:
                break
    invalid_assistant_text = (
        not isinstance(assistant_text, str)
        or not assistant_text.strip()
        or _PLACEHOLDER_TEXT in assistant_text
        or _looks_like_internal_schema(assistant_text)
    )
    if invalid_assistant_text:
        logger.warning(
            "GirlAI 结构化响应缺少有效 assistant_text，使用安全降级回复 | keys=%s | assistant_text_type=%s",
            sorted(payload.keys()),
            type(payload.get("assistant_text")).__name__,
        )
        assistant_text = _safe_fallback_text("", character_name)
        payload["degraded_capabilities"] = list(
            dict.fromkeys([*(payload.get("degraded_capabilities") or []), "assistant_text"])
        )

    model_context = dict(payload.get("model_context") or {})
    model_context.setdefault("current_model", model)
    model_context.setdefault("calls", 1)
    model_context.setdefault("fallback_used", False)
    fallback_used = is_fallback_reply(assistant_text, character_name)
    model_context["fallback_used"] = bool(model_context.get("fallback_used")) or fallback_used
    if fallback_used:
        payload["degraded_capabilities"] = list(
            dict.fromkeys([*(payload.get("degraded_capabilities") or []), "fallback_reply"])
        )
    payload["assistant_text"] = assistant_text.strip()
    payload["emotion"] = normalize_emotion(payload.get("emotion"))
    payload["intent"] = normalize_intent(payload.get("intent"))
    payload["memory_candidates"] = payload.get("memory_candidates") or []
    payload["model_context"] = model_context
    payload["schema_version"] = payload.get("schema_version", 1)

    try:
        turn = CompanionTurn.model_validate(payload)
    except AttributeError:
        turn = CompanionTurn.parse_obj(payload)
    except Exception as error:
        logger.warning("GirlAI 结构化响应校验失败，使用降级回合: %s", error)
        failure_text = _safe_fallback_text(assistant_text, character_name)
        failure_fallback = is_fallback_reply(failure_text, character_name)
        failure_context = dict(model_context)
        failure_context["fallback_used"] = bool(failure_context.get("fallback_used")) or failure_fallback
        failure_degraded = ["structured_output"]
        if failure_fallback:
            failure_degraded.append("fallback_reply")
        turn = CompanionTurn(
            assistant_text=failure_text,
            degraded_capabilities=failure_degraded,
            model_context=failure_context,
        )

    if tokens:
        turn.model_context.calls = max(turn.model_context.calls, 1)
    return turn


__all__ = ["is_fallback_reply", "parse_companion_turn"]
