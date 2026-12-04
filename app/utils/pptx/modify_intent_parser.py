"""
PPT 修改意图解析器

解析用户的自然语言修改需求，提取：
1. 目标幻灯片（第几页）
2. 修改类型（字体、布局、颜色等）
3. 具体修改内容

示例：
- "修改第三页的字体与布局" → slide=3, modify=[font, layout]
- "把标题改成微软雅黑" → slide=all, modify=[font], target=title
- "第二页的背景改成蓝色" → slide=2, modify=[color], target=background
"""

import logging
import re
from dataclasses import dataclass, field
from typing import List, Optional

logger = logging.getLogger(__name__)


@dataclass
class ModifyTarget:
    """修改目标"""
    slide_number: Optional[int] = None  # None 表示所有幻灯片
    element_type: Optional[str] = None  # title, text, background, image
    property_name: Optional[str] = None  # font, color, size, layout
    property_value: Optional[str] = None  # 具体值


@dataclass
class ModifyIntent:
    """修改意图"""
    raw_text: str
    targets: List[ModifyTarget] = field(default_factory=list)
    confidence: float = 0.0


class ModifyIntentParser:
    """修改意图解析器"""

    # 幻灯片编号模式
    SLIDE_PATTERNS = [
        r"第(\d+)页",
        r"第(\d+)张",
        r"幻灯片(\d+)",
        r"slide\s*(\d+)",
        r"第(\d+)节",
    ]

    # 中文数字页码，如「第三页」「第十二张」
    CHINESE_NUMERAL_PATTERN = r"[一二三四五六七八九十百零〇两]+"

    # 修改类型关键词
    MODIFY_KEYWORDS = {
        "font": ["字体", "字型", "font"],
        "size": ["字号", "大小", "size", "字体大小"],
        "color": ["颜色", "色彩", "color", "背景色", "字体颜色"],
        "layout": ["布局", "排版", "layout", "位置", "排列"],
        "background": ["背景", "background", "底色"],
        "style": ["样式", "风格", "style", "外观"],
    }

    # 内容替换触发词，如「把标题改成 xxx」「正文换成 xxx」
    CONTENT_TRIGGER_PATTERN = re.compile(
        r"(?:改成|改为|换成|替换成|替换为|修改为|设置为|设为|写成|写作|"
        r"文字为|内容为|标题为|正文为)\s*[：:]?\s*"
        r"[「『\"'“]?(?P<value>[^「」『』\"'“”，,。；;\n]+?)[」』\"'“”]?\s*"
        r"(?=$|[，,。；;\n])"
    )

    # 追加内容触发词，如「给第四页添加一句话：本页为补充说明」
    APPEND_CONTENT_TRIGGER_PATTERN = re.compile(
        r"(?:添加|增加|插入|补充)(?:一句|一段|一行|一句话|一段话|文本|文字|内容)?"
        r"\s*[：:]\s*(?P<value>.+)$"
    )

    # 纯数字或纯标点的「值」通常是字号/序号，不作为正文内容
    NUMERIC_VALUE_PATTERN = re.compile(r"^[\d\s.]+(?:pt|px|磅|号)?$", re.IGNORECASE)

    # 布局类取值，如「居中」「左对齐」，不能被当成标题/正文替换内容
    LAYOUT_VALUE_PATTERN = re.compile(
        r"^(?:(?:水平|垂直|横向|纵向)?(?:居中|居左|居右|居顶|居底)|"
        r"(?:左|右|顶|底|两端|分散|水平|垂直)对齐|横排|竖排)$"
    )

    # 相对字号调整，如「缩小标题字号」「把正文调大」
    RELATIVE_SIZE_PATTERN = re.compile(
        r"(?:缩小|减小|调小|变小|放大|增大|调大|变大)(?:一点|一些|一号|两号)?"
    )

    # 目标元素关键词
    ELEMENT_KEYWORDS = {
        "title": ["标题", "题目", "主标题", "title"],
        "text": ["正文", "内容", "文本", "文字", "text", "bullet", "要点"],
        "background": ["背景", "background", "底色"],
        "image": ["图片", "图像", "image", "照片"],
    }

    # 常见字体
    FONTS = [
        "微软雅黑", "宋体", "黑体", "楷体", "仿宋",
        "Arial", "Times New Roman", "Calibri", "Helvetica",
        "Georgia", "Verdana", "Tahoma", "Consolas",
    ]

    # 常见颜色
    COLORS = [
        "深蓝色", "浅蓝色", "深灰色", "浅灰色", "深绿色", "浅绿色",
        "深红色", "浅红色", "藏青色", "天蓝色", "宝蓝色", "墨蓝色",
        "深蓝", "浅蓝", "深灰", "浅灰", "深绿", "浅绿",
        "深红", "浅红", "藏青", "天蓝", "宝蓝", "墨蓝",
        "红色", "蓝色", "绿色", "黄色", "黑色", "白色",
        "紫色", "橙色", "灰色", "粉色", "青色",
        "red", "blue", "green", "yellow", "black", "white",
    ]

    def parse(self, text: str) -> ModifyIntent:
        """
        解析修改意图

        Args:
            text: 用户输入文本

        Returns:
            修改意图
        """
        if not text or not text.strip():
            return ModifyIntent(raw_text=text or "")

        intent = ModifyIntent(raw_text=text)

        # 提取幻灯片编号
        slide_numbers = self._extract_slide_numbers(text)

        # 提取修改类型
        modify_types = self._extract_modify_types(text)

        # 提取目标元素
        element_types = self._extract_element_types(text)

        # 提取具体值
        font_value = self._extract_font(text)
        color_value = self._extract_color(text)
        size_value = self._extract_size(text)
        append_value = self._extract_append_content(text)

        # 内容替换/追加：替换文本里可能自然出现「布局」「样式」等词，
        # 不能把这些词当成修改类型，否则正文替换会退化成空值修改。
        content_value = None
        if append_value and font_value is None and color_value is None and size_value is None:
            modify_types = ["append_text"]
            content_value = append_value
            if not element_types:
                element_types = ["text"]
        else:
            content_value = self._extract_content_value(text, element_types)
            if content_value:
                remaining_text = text.replace(content_value, "", 1)
                is_layout_value = (
                    self.LAYOUT_VALUE_PATTERN.match(content_value) is not None
                    and any(
                        word in remaining_text for word in ("布局", "排版", "位置", "排列")
                    )
                )
                if is_layout_value:
                    content_value = None
                    if "layout" not in modify_types:
                        modify_types.append("layout")
            if content_value:
                remaining_text = text.replace(content_value, "", 1)
                if not any(word in remaining_text for word in ("布局", "排版", "位置", "排列")):
                    modify_types = [kind for kind in modify_types if kind != "layout"]
                if not any(word in remaining_text for word in ("样式", "风格", "外观")):
                    modify_types = [kind for kind in modify_types if kind != "style"]
                if "content" not in modify_types:
                    modify_types.append("content")

        # 如果提取到了字体/颜色值但没有对应的修改类型，自动补充
        if font_value and "font" not in modify_types:
            modify_types.append("font")
        if color_value and "color" not in modify_types and "background" not in element_types:
            modify_types.append("color")
        if size_value and "size" not in modify_types:
            modify_types.append("size")

        # 背景色必须作为整页背景应用，不能退化成批量修改文字颜色。
        if "background" in element_types and color_value:
            if not any(kind in ("title", "text") for kind in element_types):
                modify_types = [kind for kind in modify_types if kind != "color"]
            if "background" not in modify_types:
                modify_types.append("background")

        # 只有有明确修改类型或具体值时才创建目标
        if not modify_types:
            return intent

        # 构建修改目标
        if slide_numbers:
            for slide_num in slide_numbers:
                for modify_type in modify_types:
                    target = ModifyTarget(
                        slide_number=slide_num,
                        property_name=modify_type,
                        element_type=self._element_for_type(modify_type, element_types),
                        property_value=self._value_for_type(
                            modify_type, font_value, color_value, size_value, content_value
                        )
                    )
                    intent.targets.append(target)
        else:
            # 没有指定幻灯片，修改所有
            for modify_type in modify_types:
                target = ModifyTarget(
                    slide_number=None,
                    property_name=modify_type,
                    element_type=self._element_for_type(modify_type, element_types),
                    property_value=self._value_for_type(
                        modify_type, font_value, color_value, size_value, content_value
                    )
                )
                intent.targets.append(target)

        # 计算置信度
        intent.confidence = self._calculate_confidence(intent)

        return intent

    def _extract_slide_numbers(self, text: str) -> List[int]:
        """提取幻灯片编号"""
        numbers = []
        for pattern in self.SLIDE_PATTERNS:
            matches = re.findall(pattern, text)
            numbers.extend(int(m) for m in matches)

        chinese_patterns = [
            rf"第({self.CHINESE_NUMERAL_PATTERN})页",
            rf"第({self.CHINESE_NUMERAL_PATTERN})张",
            rf"第({self.CHINESE_NUMERAL_PATTERN})节",
            rf"幻灯片\s*({self.CHINESE_NUMERAL_PATTERN})",
        ]
        for pattern in chinese_patterns:
            matches = re.findall(pattern, text)
            numbers.extend(
                value for value in (self._chinese_to_int(m) for m in matches)
                if value is not None
            )
        return list(set(numbers))

    @staticmethod
    def _chinese_to_int(text: str) -> Optional[int]:
        """将一到九百九十九的中文数字转换为整数"""
        digits = {
            "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
        }
        total = 0
        current = 0
        for char in text:
            if char in digits:
                current = digits[char]
            elif char == "十":
                total += (current or 1) * 10
                current = 0
            elif char == "百":
                total += (current or 1) * 100
                current = 0
            else:
                return None
        return total + current

    def _extract_modify_types(self, text: str) -> List[str]:
        """提取修改类型"""
        types = []
        text_lower = text.lower()
        for type_name, keywords in self.MODIFY_KEYWORDS.items():
            for keyword in keywords:
                if keyword in text_lower:
                    types.append(type_name)
                    break
        return list(set(types))

    def _extract_element_types(self, text: str) -> List[str]:
        """提取目标元素类型"""
        types = []
        text_lower = text.lower()
        for element_name, keywords in self.ELEMENT_KEYWORDS.items():
            for keyword in keywords:
                if keyword in text_lower:
                    types.append(element_name)
                    break
        # 保留优先级：同时出现「标题文字」时按标题处理。
        return list(dict.fromkeys(types))

    @staticmethod
    def _element_for_type(modify_type: str, element_types: List[str]) -> Optional[str]:
        """Pick the element that matches the property instead of reusing the first one."""
        if modify_type == "background":
            return "background"
        for kind in element_types:
            if kind != "background":
                return kind
        return element_types[0] if element_types else None

    def _extract_font(self, text: str) -> Optional[str]:
        """提取字体名称"""
        for font in self.FONTS:
            if font in text:
                return font
        return None

    def _extract_color(self, text: str) -> Optional[str]:
        """提取颜色"""
        for color in sorted(self.COLORS, key=len, reverse=True):
            if color in text:
                return color
        return None

    # 字号值：`字号改成 24`、`字体大小: 18`、`20pt`、`24 磅`
    SIZE_PATTERNS = [
        r"(?:字号|字体大小|大小)\s*[:：=]?\s*(?:改成|改为|设为|调整到|到|为)?\s*(\d{1,3})",
        r"(\d{1,3})\s*(?:pt|磅|号|像素|px)",
    ]

    def _extract_size(self, text: str) -> Optional[str]:
        """提取字号（返回数字字符串，供 PPTModifier 解析）"""
        for pattern in self.SIZE_PATTERNS:
            match = re.search(pattern, text, re.IGNORECASE)
            if match:
                return match.group(1)
        relative = self.RELATIVE_SIZE_PATTERN.search(text)
        if relative and ("字号" in text or "字体大小" in text):
            keyword = relative.group(0)
            return "放大" if any(word in keyword for word in ("放大", "增大", "调大", "变大")) else "缩小"
        return None

    def _extract_append_content(self, text: str) -> Optional[str]:
        """提取需要追加到页面的文本。"""
        match = self.APPEND_CONTENT_TRIGGER_PATTERN.search(text)
        if not match:
            return None
        value = match.group("value").strip().strip("，。,.;；")
        if not value:
            return None
        return value

    def _extract_content_value(
        self, text: str, element_types: List[str]
    ) -> Optional[str]:
        """提取正文/标题替换后的文本内容。"""
        if not any(kind in ("title", "text") for kind in element_types):
            return None

        match = self.CONTENT_TRIGGER_PATTERN.search(text)
        if not match:
            return None

        value = match.group("value").strip()
        # 兼容「改成：xxx」「改成 是：xxx」等写法，避免把分隔符带入标题正文。
        value = re.sub(r"^(?:[：:]+\s*|(?:为|是)\s*[：:]?\s*)", "", value)
        value = value.strip().strip("，。,.;；")
        if not value or self.NUMERIC_VALUE_PATTERN.match(value):
            return None
        if self._extract_font(value) or self._extract_color(value):
            return None
        return value

    @staticmethod
    def _value_for_type(
        modify_type: str,
        font_value: Optional[str],
        color_value: Optional[str],
        size_value: Optional[str],
        content_value: Optional[str] = None,
    ) -> Optional[str]:
        """按修改类型返回对应的具体值"""
        if modify_type == "font":
            return font_value
        if modify_type == "color":
            return color_value
        if modify_type == "size":
            return size_value
        if modify_type == "content":
            return content_value
        if modify_type == "append_text":
            return content_value
        if modify_type == "background":
            return color_value
        return None

    def _calculate_confidence(self, intent: ModifyIntent) -> float:
        """计算置信度"""
        if not intent.targets:
            return 0.0

        score = 0.0

        # 有明确的幻灯片编号
        if any(t.slide_number for t in intent.targets):
            score += 0.3

        # 有明确的修改类型
        if any(t.property_name for t in intent.targets):
            score += 0.3

        # 有明确的修改值
        if any(t.property_value for t in intent.targets):
            score += 0.4

        return min(1.0, score)


def parse_modify_intent(text: str) -> ModifyIntent:
    """
    解析修改意图

    Args:
        text: 用户输入文本

    Returns:
        修改意图
    """
    parser = ModifyIntentParser()
    return parser.parse(text)


def format_modify_intent(intent: ModifyIntent) -> str:
    """
    格式化修改意图为可读字符串

    Args:
        intent: 修改意图

    Returns:
        可读字符串
    """
    if not intent.targets:
        return "未识别到修改意图"

    parts = []
    for target in intent.targets:
        slide_str = f"第{target.slide_number}页" if target.slide_number else "所有页"
        element_str = target.element_type or "整体"
        property_str = target.property_name or "样式"
        if property_str == element_str:
            property_str = ""
        value_str = f"→ {target.property_value}" if target.property_value else ""

        parts.append(" ".join(
            part for part in (slide_str, element_str, property_str, value_str) if part
        ))

    return "；".join(parts)
