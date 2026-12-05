"""Deterministic PPT layout quality checks and bounded reflow actions."""

import re
from dataclasses import dataclass, field
from typing import Any

from app.utils.pptx.semantic_planner import CAPACITY_BY_TYPE


@dataclass(frozen=True)
class QualityIssue:
    issue_type: str
    slide_id: str
    severity: str
    message: str
    element_ids: tuple[str, ...] = ()
    fix_action: str | None = None


@dataclass
class QualityReport:
    issues: list[QualityIssue] = field(default_factory=list)
    slide_scores: dict[str, float] = field(default_factory=dict)
    reflow_attempts: dict[str, int] = field(default_factory=dict)
    manual_review_slides: list[str] = field(default_factory=list)

    @property
    def overall_score(self) -> float:
        if not self.slide_scores:
            return 100.0
        return round(sum(self.slide_scores.values()) / len(self.slide_scores), 2)


_PLACEHOLDER = re.compile(
    r"^(?:已完成任务列表和当前状态|说明需要的资源类型和数量|待补充|待完善|"
    r"示例内容|此处填写|请填写|TODO)(?:[。；;，,：:].*)?$",
    re.IGNORECASE,
)

_BOILERPLATE_PATTERNS = (
    re.compile(r"^(?:总结|概述).{0,60}(?:核心结论|关键结论).{0,60}(?:行动|下一步|计划)"),
    re.compile(r"^把一次完整任务从\s*\d+\s*个步骤"),
    re.compile(r"^(?:推荐|建议).{0,12}关键场景闭环"),
    re.compile(r"^以结果验证换取"),
    re.compile(r"^(?:用户)?完成率.{0,50}达标后扩大投入"),
    re.compile(r"^以.{0,60}评估路径[。.]?$"),
    re.compile(r"要把.{0,40}转成可验收结果"),
)
_ENUM_MARKER = re.compile(r"(?:[一二三四五六七八九十]+、|[①-⑩]|(?:^|\s)\d+[.、]\s)")
_SEVERITY_PENALTY = {"high": 15.0, "medium": 8.0, "low": 4.0}


def is_placeholder_content(text: str) -> bool:
    """True when text is an unfilled template sentence rather than final copy."""
    return bool(_PLACEHOLDER.match(str(text or "").strip()))


def is_boilerplate_content(text: str) -> bool:
    """True when copy is a reusable template sentence instead of page-specific detail."""
    normalized = str(text or "").strip()
    return bool(normalized) and any(pattern.search(normalized) for pattern in _BOILERPLATE_PATTERNS)


def _fold(text: str) -> str:
    return "".join(char for char in str(text or "") if char.isalnum())


def _content_texts(slide: dict[str, Any]) -> list[str]:
    blocks = slide.get("content_blocks") or slide.get("blocks") or []
    texts: list[str] = []
    for block in blocks:
        value = block.get("content") if isinstance(block, dict) else block
        value = str(value or "").strip()
        if value:
            texts.append(value)
    content = slide.get("content")
    if isinstance(content, list):
        texts.extend(str(item).strip() for item in content if str(item or "").strip())
    elif isinstance(content, str) and content.strip():
        texts.append(content.strip())
    return list(dict.fromkeys(texts))


def _content_issues(slide: dict[str, Any], slide_id: str, capacity: dict[str, Any]) -> list[QualityIssue]:
    """Check semantic slide copy, which carries no rendered geometry."""
    if not any(key in slide for key in ("title", "key_message", "content_blocks", "content")):
        return []
    if _normalized_slide_type(slide) in {"cover", "closing", "section"}:
        return []
    issues: list[QualityIssue] = []
    title = str(slide.get("title") or "").strip()
    key_message = str(slide.get("key_message") or "").strip()
    texts = _content_texts(slide)
    max_title = capacity.get("max_title_chars")
    if not title:
        issues.append(QualityIssue("missing_title", slide_id, "high", "页面缺少标题"))
    elif max_title and len(title) > max_title:
        issues.append(QualityIssue("title_too_long", slide_id, "medium", "标题超出页面容量预算"))
    if not texts:
        issues.append(QualityIssue("empty_body", slide_id, "high", "页面没有可展示的正文内容"))
        return issues
    if sum(len(text) for text in texts) < 24:
        issues.append(QualityIssue("thin_content", slide_id, "medium", "正文信息量过低，难以支撑页面结论"))
    if any(is_placeholder_content(text) for text in texts):
        issues.append(QualityIssue("placeholder_content", slide_id, "high", "正文包含未替换的占位内容"))
    if any(is_boilerplate_content(text) for text in [key_message, *texts]):
        issues.append(QualityIssue("generic_boilerplate", slide_id, "high", "正文包含通用模板语句，需要替换为本页具体内容"))
    repeated_prefixes = [text[:12] for text in texts if len(text) >= 12]
    if len(repeated_prefixes) >= 3 and len(set(repeated_prefixes)) == 1:
        issues.append(QualityIssue("repeated_block_prefix", slide_id, "medium", "多条正文重复相同开头，缺少独立信息点"))
    if any(len(text) >= 80 and len(_ENUM_MARKER.findall(text)) >= 2 for text in texts):
        issues.append(QualityIssue("content_not_atomic", slide_id, "medium", "单条正文包含多个章节，建议拆分为可读要点"))
    folded_claim = _fold(key_message)
    if folded_claim and any(folded_claim in _fold(text) for text in texts):
        issues.append(QualityIssue("conclusion_repeats_body", slide_id, "medium", "核心结论与正文重复，缺少提炼"))
    return issues


def _rgb(value: str) -> tuple[float, float, float]:
    value = value.lstrip("#")
    if len(value) != 6:
        return (0.0, 0.0, 0.0)
    channels = [int(value[index:index + 2], 16) / 255 for index in (0, 2, 4)]
    return tuple(channel / 12.92 if channel <= 0.04045 else ((channel + 0.055) / 1.055) ** 2.4 for channel in channels)


def contrast_ratio(first: str, second: str) -> float:
    luminance = lambda color: 0.2126 * color[0] + 0.7152 * color[1] + 0.0722 * color[2]
    left, right = luminance(_rgb(first)), luminance(_rgb(second))
    return (max(left, right) + 0.05) / (min(left, right) + 0.05)


def _intersection(first: dict[str, Any], second: dict[str, Any]) -> float:
    left = max(first["left"], second["left"])
    top = max(first["top"], second["top"])
    right = min(first["left"] + first["width"], second["left"] + second["width"])
    bottom = min(first["top"] + first["height"], second["top"] + second["height"])
    return max(0, right - left) * max(0, bottom - top)


def check_slide(slide: dict[str, Any], previous_layout: str | None = None, repeated_layouts: int = 0) -> list[QualityIssue]:
    slide_id = str(slide.get("id", slide.get("slide_id", "unknown")))
    width, height = slide.get("width", 13.333), slide.get("height", 7.5)
    margin = slide.get("safe_margin", 0.5)
    elements = slide.get("elements", [])
    capacity = slide.get("capacity") or CAPACITY_BY_TYPE.get(
        _normalized_slide_type(slide), {}
    )
    issues: list[QualityIssue] = _content_issues(slide, slide_id, capacity)
    content_count = slide.get("content_block_count", len(slide.get("content_blocks", [])))
    max_items = capacity.get("max_items")
    if max_items is not None and content_count > max_items:
        issues.append(QualityIssue("content_density", slide_id, "high", "页面内容超过容量预算", (), "reduce_content_blocks"))
    for element in elements:
        element_id = str(element.get("id", "unknown"))
        if element.get("text_overflow") or element.get("measured_height", element.get("height", 0)) > element.get("height", 0):
            issues.append(QualityIssue("text_overflow", slide_id, "high", "文本超出文本框边界", (element_id,), "reduce_text_or_switch_layout"))
        if element.get("type") in {"text", "chart", "image", "shape"} and (
            element.get("left", 0) < margin or element.get("top", 0) < margin
            or element.get("left", 0) + element.get("width", 0) > width - margin
            or element.get("top", 0) + element.get("height", 0) > height - margin
        ):
            issues.append(QualityIssue("unsafe_margin", slide_id, "medium", "关键元素超出页面安全区", (element_id,), "move_into_safe_area"))
        if element.get("type") == "text" and contrast_ratio(element.get("foreground", "#000000"), element.get("background", "#FFFFFF")) < (3 if element.get("font_size", 16) >= 24 else 4.5):
            issues.append(QualityIssue("low_contrast", slide_id, "high", "文字对比度低于可读性阈值", (element_id,), "adjust_text_color"))
        if element.get("type") == "text":
            minimum = 24 if element.get("role") in {"title", "heading"} or element_id == "title" else 14
            if element.get("font_size", minimum) < minimum:
                issues.append(QualityIssue("font_size_floor", slide_id, "high", "文字字号低于令牌下限", (element_id,), "raise_font_size"))
        if element.get("type") == "image" and element.get("source_width") and element.get("source_height"):
            source_ratio = element["source_width"] / element["source_height"]
            display_ratio = element.get("width", 1) / max(element.get("height", 1), 0.001)
            if abs(display_ratio / source_ratio - 1) > 0.02 and not element.get("cropped"):
                issues.append(QualityIssue("image_distortion", slide_id, "high", "图片显示比例偏离原始比例", (element_id,), "preserve_aspect_ratio"))
    for index, first in enumerate(elements):
        if first.get("decorative"):
            continue
        for second in elements[index + 1:]:
            if second.get("decorative"):
                continue
            overlap = _intersection(first, second)
            smaller = min(first.get("width", 0) * first.get("height", 0), second.get("width", 0) * second.get("height", 0))
            if smaller and overlap / smaller > 0.02:
                issues.append(QualityIssue("element_overlap", slide_id, "high", "非装饰元素重叠面积超过阈值", (str(first.get("id")), str(second.get("id"))), "reposition_elements"))
    if previous_layout and slide.get("layout") == previous_layout and repeated_layouts > 2:
        issues.append(QualityIssue("layout_repetition", slide_id, "medium", "相同布局连续出现超过两页", fix_action="switch_layout"))
    return issues


def _normalized_slide_type(slide: dict[str, Any]) -> str:
    value = str(slide.get("slide_type") or slide.get("type") or "key_points").strip().lower()
    aliases = {"title": "cover", "content": "key_points", "chart": "data", "data_chart": "data", "end": "closing"}
    value = aliases.get(value, value)
    return value if value in CAPACITY_BY_TYPE else "key_points"


class AutoReflowEngine:
    """Apply only deterministic, bounded layout fixes."""

    max_attempts = 2
    _ACTION_PRIORITY = {
        "reduce_content_blocks": 1,
        "switch_layout": 2,
        "move_into_safe_area": 3,
        "raise_font_size": 4,
        "adjust_text_color": 5,
        "preserve_aspect_ratio": 6,
    }

    def reflow(self, slide: dict[str, Any], issues: list[QualityIssue], report: QualityReport) -> dict[str, Any]:
        slide_id = str(slide.get("id", slide.get("slide_id", "unknown")))
        attempts = report.reflow_attempts.get(slide_id, 0)
        if attempts >= self.max_attempts:
            if slide_id not in report.manual_review_slides:
                report.manual_review_slides.append(slide_id)
            return slide
        fixed = dict(slide)
        fixed["elements"] = [dict(element) for element in slide.get("elements", [])]
        for issue in sorted(issues, key=lambda item: self._ACTION_PRIORITY.get(item.fix_action, 99)):
            if issue.fix_action == "reduce_content_blocks":
                if slide.get("preserve_content"):
                    if slide_id not in report.manual_review_slides:
                        report.manual_review_slides.append(slide_id)
                    continue
                fixed["content_blocks"] = list(fixed.get("content_blocks", []))[: fixed.get("capacity", {}).get("max_items", 6)]
                fixed["content_block_count"] = len(fixed["content_blocks"])
            elif issue.fix_action == "switch_layout":
                fixed["layout"] = fixed.get("fallback_layout", "content_only")
            elif issue.fix_action == "raise_font_size":
                for element in fixed["elements"]:
                    if element.get("id") in issue.element_ids:
                        element["font_size"] = max(24 if element.get("id") == "title" else 14, element.get("font_size", 0))
            elif issue.fix_action == "adjust_text_color":
                for element in fixed["elements"]:
                    if element.get("id") in issue.element_ids:
                        element["foreground"] = "#000000" if element.get("background", "#FFFFFF").upper() in {"#FFFFFF", "FFFFFF"} else "#FFFFFF"
            if issue.fix_action == "move_into_safe_area":
                for element in fixed["elements"]:
                    if element.get("id") in issue.element_ids:
                        element["left"] = max(slide.get("safe_margin", 0.5), element.get("left", 0))
                        element["top"] = max(slide.get("safe_margin", 0.5), element.get("top", 0))
            elif issue.fix_action == "preserve_aspect_ratio":
                for element in fixed["elements"]:
                    if element.get("id") in issue.element_ids:
                        element["cropped"] = True
        report.reflow_attempts[slide_id] = attempts + 1
        return fixed


def check_deck(slides: list[dict[str, Any]]) -> QualityReport:
    report = QualityReport()
    previous_layout = None
    repeated_layouts = 0
    for slide in slides:
        layout = slide.get("layout")
        repeated_layouts = repeated_layouts + 1 if layout == previous_layout else 1
        issues = check_slide(slide, previous_layout, repeated_layouts)
        report.issues.extend(issues)
        penalty = sum(_SEVERITY_PENALTY.get(issue.severity, 10.0) for issue in issues)
        report.slide_scores[str(slide.get("id", slide.get("slide_id", "unknown")))] = max(0, 100 - penalty)
        previous_layout = layout
    return report
