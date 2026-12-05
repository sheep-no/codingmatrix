"""
PPT 修改处理器

根据修改意图修改 PPTX 文件，支持：
- 修改字体
- 修改字号
- 修改颜色
- 修改布局

流程：
1. 解析修改意图
2. 读取 PPTX 文件
3. 应用修改
4. 保存新 PPTX 文件
"""

import logging
from pathlib import Path

from pptx import Presentation
from pptx.dml.color import RGBColor
from pptx.enum.shapes import PP_PLACEHOLDER
from pptx.util import Pt

from app.utils.pptx.modify_intent_parser import ModifyIntent, ModifyTarget

logger = logging.getLogger(__name__)

# 颜色映射
COLOR_MAP = {
    "红色": RGBColor(0xFF, 0x00, 0x00),
    "蓝色": RGBColor(0x00, 0x00, 0xFF),
    "绿色": RGBColor(0x00, 0xFF, 0x00),
    "黄色": RGBColor(0xFF, 0xFF, 0x00),
    "黑色": RGBColor(0x00, 0x00, 0x00),
    "白色": RGBColor(0xFF, 0xFF, 0xFF),
    "紫色": RGBColor(0x80, 0x00, 0x80),
    "橙色": RGBColor(0xFF, 0xA5, 0x00),
    "灰色": RGBColor(0x80, 0x80, 0x80),
    "粉色": RGBColor(0xFF, 0xC0, 0xCB),
    "青色": RGBColor(0x00, 0xFF, 0xFF),
    "深蓝色": RGBColor(0x1E, 0x3A, 0x8A),
    "浅蓝色": RGBColor(0xBF, 0xDB, 0xFE),
    "深灰色": RGBColor(0x33, 0x41, 0x55),
    "浅灰色": RGBColor(0xE2, 0xE8, 0xF0),
    "深绿色": RGBColor(0x16, 0x65, 0x34),
    "浅绿色": RGBColor(0xDC, 0xFC, 0xE7),
    "深红色": RGBColor(0x7F, 0x1D, 0x1D),
    "浅红色": RGBColor(0xFE, 0xE2, 0xE2),
    "藏青色": RGBColor(0x1E, 0x29, 0x3B),
    "天蓝色": RGBColor(0x38, 0xBD, 0xF8),
    "宝蓝色": RGBColor(0x1D, 0x4E, 0xD8),
    "墨蓝色": RGBColor(0x0F, 0x17, 0x2A),
    "深蓝": RGBColor(0x1E, 0x3A, 0x8A),
    "浅蓝": RGBColor(0xBF, 0xDB, 0xFE),
    "深灰": RGBColor(0x33, 0x41, 0x55),
    "浅灰": RGBColor(0xE2, 0xE8, 0xF0),
    "深绿": RGBColor(0x16, 0x65, 0x34),
    "浅绿": RGBColor(0xDC, 0xFC, 0xE7),
    "深红": RGBColor(0x7F, 0x1D, 0x1D),
    "浅红": RGBColor(0xFE, 0xE2, 0xE2),
    "藏青": RGBColor(0x1E, 0x29, 0x3B),
    "天蓝": RGBColor(0x38, 0xBD, 0xF8),
    "宝蓝": RGBColor(0x1D, 0x4E, 0xD8),
    "墨蓝": RGBColor(0x0F, 0x17, 0x2A),
    "red": RGBColor(0xFF, 0x00, 0x00),
    "blue": RGBColor(0x00, 0x00, 0xFF),
    "green": RGBColor(0x00, 0xFF, 0x00),
    "yellow": RGBColor(0xFF, 0xFF, 0x00),
    "black": RGBColor(0x00, 0x00, 0x00),
    "white": RGBColor(0xFF, 0xFF, 0xFF),
}


class PPTModifier:
    """PPT 修改器"""

    def __init__(self, pptx_path: str):
        """
        初始化修改器

        Args:
            pptx_path: PPTX 文件路径
        """
        self.pptx_path = Path(pptx_path)
        if not self.pptx_path.exists():
            raise FileNotFoundError(f"PPTX 文件不存在：{pptx_path}")

        self.prs = Presentation(str(self.pptx_path))

    def apply_modifications(self, intent: ModifyIntent, output_path: str) -> bool:
        """
        应用修改

        Args:
            intent: 修改意图
            output_path: 输出路径

        Returns:
            是否成功
        """
        try:
            any_applied = False
            for target in intent.targets:
                if self._apply_target(target):
                    any_applied = True

            if not any_applied:
                logger.warning("所有修改目标均未生效（幻灯片不存在或无匹配元素）")
                return False

            # 保存
            self.prs.save(output_path)
            logger.info(f"修改完成，保存到：{output_path}")
            return True

        except Exception as e:
            logger.error(f"应用修改失败：{e}")
            return False

    def _apply_target(self, target: ModifyTarget) -> bool:
        """应用单个修改目标，返回是否有实际修改"""
        if target.slide_number:
            slide_idx = target.slide_number - 1
            if 0 <= slide_idx < len(self.prs.slides):
                slide = self.prs.slides[slide_idx]
                if target.property_name == "background":
                    return self._apply_background(slide, target.property_value)
                return self._modify_slide(slide, target) > 0
            else:
                logger.warning(f"幻灯片 {target.slide_number} 不存在（共 {len(self.prs.slides)} 页）")
                return False
        else:
            changed = 0
            for slide in self.prs.slides:
                if target.property_name == "background":
                    changed += int(self._apply_background(slide, target.property_value))
                else:
                    changed += self._modify_slide(slide, target)
            return changed > 0

    def _modify_slide(self, slide, target: ModifyTarget):
        """修改单个幻灯片"""
        changed = 0
        title_shape = (
            self._find_title_shape(slide)
            if target.element_type == "title"
            else None
        )
        title_id = title_shape.shape_id if title_shape is not None else None

        if target.property_name == "append_text" and target.property_value:
            append_shape = title_shape if title_shape is not None else self._find_body_shape(slide)
            if append_shape is None or not append_shape.has_text_frame:
                return 0
            self._append_text(append_shape.text_frame, target.property_value)
            return 1

        for shape in slide.shapes:
            if not shape.has_text_frame:
                continue
            is_title = title_id is not None and shape.shape_id == title_id
            if target.element_type == "title" and not is_title:
                continue
            changed += self._modify_text_frame(
                shape.text_frame, target, shape, is_title=is_title
            )
        return changed

    def _modify_text_frame(
        self, text_frame, target: ModifyTarget, shape=None, is_title=False
    ):
        """修改文本框"""
        changed = 0
        for para in text_frame.paragraphs:
            # 检查是否是目标元素
            if not is_title and not self._is_target_element(para, target, shape):
                continue

            # 应用修改
            if target.property_name == "font" and target.property_value:
                self._apply_font(para, target.property_value)
                changed += 1

            elif target.property_name == "size" and target.property_value:
                self._apply_font_size(para, target.property_value, shape)
                changed += 1

            elif target.property_name == "color" and target.property_value:
                self._apply_color(para, target.property_value)
                changed += 1

            elif target.property_name == "content" and target.property_value:
                self._apply_content(para, target.property_value)
                changed += 1
        return changed

    def _find_body_shape(self, slide):
        """选一个正文文本框用于追加内容，优先文字最多的非标题形状。"""
        best_shape = None
        best_length = -1
        for shape in slide.shapes:
            if not shape.has_text_frame:
                continue
            if self._is_title_placeholder(shape):
                continue
            length = len(shape.text_frame.text.strip())
            if length > best_length:
                best_shape = shape
                best_length = length
        return best_shape

    @staticmethod
    def _is_title_placeholder(shape) -> bool:
        """标题占位符的段落字号通常继承自版式，需要按占位符类型判断。"""
        if shape is None or not getattr(shape, "is_placeholder", False):
            return False
        try:
            placeholder_type = shape.placeholder_format.type
        except (ValueError, AttributeError):
            return False
        return placeholder_type in (PP_PLACEHOLDER.TITLE, PP_PLACEHOLDER.CENTER_TITLE)

    def _find_title_shape(self, slide):
        """选出幻灯片的标题文本框：优先标题占位符，其次字号最大的文本框。"""
        best_shape = None
        best_key = None
        for shape in slide.shapes:
            if not shape.has_text_frame or not shape.text_frame.text.strip():
                continue
            if self._is_title_placeholder(shape):
                return shape
            max_size = max(
                (
                    para.font.size.pt
                    for para in shape.text_frame.paragraphs
                    if para.font.size is not None
                ),
                default=0.0,
            )
            top = shape.top if shape.top is not None else 0
            key = (max_size, -top)
            if best_key is None or key > best_key:
                best_key = key
                best_shape = shape
        return best_shape

    def _is_target_element(self, para, target: ModifyTarget, shape=None) -> bool:
        """检查是否是目标元素"""
        if not target.element_type:
            return True  # 没有指定元素类型，修改所有

        text = para.text.strip()
        if not text:
            return False

        # 判断元素类型
        if target.element_type == "title":
            if self._is_title_placeholder(shape):
                return True
            # 标题判断：字号>=24pt，或加粗且字号>=18pt，或段落索引为0（首段通常是标题）
            font_size = para.font.size
            is_bold = para.font.bold
            if font_size and font_size >= Pt(24):
                return True
            if is_bold and font_size and font_size >= Pt(18):
                return True
            # 无字号信息时，加粗文本也视为标题候选
            if font_size is None and is_bold:
                return True
            return False

        elif target.element_type == "text":
            # 正文：非标题元素
            font_size = para.font.size
            is_bold = para.font.bold
            if font_size and font_size >= Pt(24):
                return False
            if is_bold and font_size is None:
                return False  # 无法确定，保守不匹配
            return True

        return True

    def _apply_font(self, para, font_name: str):
        """应用字体"""
        try:
            para.font.name = font_name
            for run in para.runs:
                run.font.name = font_name
            logger.debug(f"字体修改为：{font_name}")
        except Exception as e:
            logger.warning(f"修改字体失败：{e}")

    def _apply_font_size(self, para, size_str: str, shape=None):
        """应用字号"""
        try:
            # 提取数字
            import re
            if size_str in {"放大", "缩小"}:
                current = para.font.size.pt if para.font.size is not None else None
                if current is None and shape is not None and shape.has_text_frame:
                    current = max(
                        (
                            item.font.size.pt
                            for item in shape.text_frame.paragraphs
                            if item.font.size is not None
                        ),
                        default=24.0,
                    )
                current = current or 24.0
                size = max(8, min(96, round(current * (1.15 if size_str == "放大" else 0.85))))
                para.font.size = Pt(size)
                logger.debug(f"字号{'放大' if size_str == '放大' else '缩小'}为：{size}pt")
                return
            match = re.search(r'(\d+)', size_str)
            if match:
                size = int(match.group(1))
                para.font.size = Pt(size)
                logger.debug(f"字号修改为：{size}pt")
        except Exception as e:
            logger.warning(f"修改字号失败：{e}")

    def _apply_color(self, para, color_str: str):
        """应用颜色"""
        if not color_str:
            return
        try:
            color = self._resolve_color(color_str)
            if color:
                para.font.color.rgb = color
                logger.debug(f"颜色修改为：{color_str}")
            else:
                logger.warning(f"未识别的颜色值：{color_str}，支持的颜色：{list(COLOR_MAP.keys())[:10]}...")
        except Exception as e:
            logger.warning(f"修改颜色失败：{e}")

    @staticmethod
    def _resolve_color(color_str: str):
        """把颜色名或 #RRGGBB 解析为 RGBColor。"""
        color = COLOR_MAP.get(color_str.lower())
        if color:
            return color
        if color_str.startswith("#"):
            hex_color = color_str.lstrip("#")
            if len(hex_color) == 6:
                try:
                    return RGBColor(
                        int(hex_color[0:2], 16),
                        int(hex_color[2:4], 16),
                        int(hex_color[4:6], 16),
                    )
                except ValueError:
                    logger.warning(f"无效的十六进制颜色值：{color_str}")
            else:
                logger.warning(f"十六进制颜色格式错误（需6位）：{color_str}")
        return None

    def _apply_background(self, slide, color_str: str) -> bool:
        """设置整页背景色（写入 p:bg），而不是修改页面文字颜色。"""
        color = self._resolve_color(color_str or "")
        if color is None:
            logger.warning(f"未识别的背景颜色值：{color_str}")
            return False
        fill = slide.background.fill
        fill.solid()
        fill.fore_color.rgb = color
        logger.debug(f"背景颜色修改为：{color_str}")
        return True

    def _append_text(self, text_frame, text: str):
        """在文本框末尾追加一段文本。"""
        para = text_frame.add_paragraph()
        para.text = text
        logger.debug(f"追加文本：{text}")

    def _apply_content(self, para, text: str):
        """替换段落文本，保留首个 run 的字体格式。"""
        if para.runs:
            para.runs[0].text = text
            for run in para.runs[1:]:
                run.text = ""
        else:
            para.add_run().text = text
        logger.debug(f"文本替换为：{text}")


def modify_ppt(
    pptx_path: str,
    intent: ModifyIntent,
    output_path: str
) -> bool:
    """
    修改 PPT

    Args:
        pptx_path: 输入 PPTX 路径
        intent: 修改意图
        output_path: 输出 PPTX 路径

    Returns:
        是否成功
    """
    modifier = PPTModifier(pptx_path)
    return modifier.apply_modifications(intent, output_path)
