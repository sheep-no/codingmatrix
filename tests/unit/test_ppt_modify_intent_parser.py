"""
PPT 修改意图解析器和修改器单元测试

测试自然语言修改意图解析和 PPTX 修改功能
"""
import pytest
import sys
import os
import tempfile
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))

from app.utils.pptx.modify_intent_parser import (
    ModifyIntentParser,
    ModifyIntent,
    ModifyTarget,
    parse_modify_intent,
    format_modify_intent
)


class TestModifyIntentParser:
    """测试修改意图解析器"""

    def setup_method(self):
        self.parser = ModifyIntentParser()

    def test_parse_slide_number(self):
        """测试幻灯片编号提取"""
        intent = self.parser.parse("修改第3页的字体")
        assert len(intent.targets) > 0
        assert intent.targets[0].slide_number == 3

    def test_parse_slide_number_chinese(self):
        """测试中文数字幻灯片编号"""
        intent = self.parser.parse("第3张幻灯片改成蓝色")
        assert len(intent.targets) > 0
        assert intent.targets[0].slide_number == 3

    def test_parse_slide_number_english(self):
        """测试英文幻灯片编号"""
        intent = self.parser.parse("slide 5 的字体改成宋体")
        assert len(intent.targets) > 0
        assert intent.targets[0].slide_number == 5

    def test_parse_slide_number_chinese_numerals(self):
        """中文数字页码应限定到对应幻灯片，不能退化成全部页"""
        cases = {
            "修改第三页的字体为微软雅黑": 3,
            "第二页的背景改成蓝色": 2,
            "第十二页标题字号改成24": 12,
            "第九十九页字体改成黑体": 99,
            "第一百零二页字体改成黑体": 102,
        }
        for text, expected in cases.items():
            intent = self.parser.parse(text)
            assert intent.targets, text
            assert {t.slide_number for t in intent.targets} == {expected}, text

    def test_parse_slide_number_chinese_ten_forms(self):
        """十、十五、二十等写法应正确换算"""
        assert self.parser.parse("第十页字体改成黑体").targets[0].slide_number == 10
        assert self.parser.parse("第十五张背景改成蓝色").targets[0].slide_number == 15
        assert self.parser.parse("第二十页字体改成黑体").targets[0].slide_number == 20

    def test_parse_no_slide_number(self):
        """测试没有指定幻灯片编号"""
        intent = self.parser.parse("把标题改成微软雅黑")
        assert len(intent.targets) > 0
        assert intent.targets[0].slide_number is None

    def test_parse_font_modification(self):
        """测试字体修改意图"""
        intent = self.parser.parse("修改第3页的字体为微软雅黑")
        assert len(intent.targets) > 0
        target = intent.targets[0]
        assert target.slide_number == 3
        assert target.property_name == "font"
        assert target.property_value == "微软雅黑"

    def test_parse_color_modification(self):
        """测试颜色修改意图"""
        intent = self.parser.parse("第2页的背景改成蓝色")
        assert len(intent.targets) > 0
        target = intent.targets[0]
        assert target.slide_number == 2
        assert target.property_name in ["color", "background"]

    def test_parse_size_modification(self):
        """测试字号修改意图"""
        intent = self.parser.parse("把正文字号改成24")
        assert len(intent.targets) > 0
        target = intent.targets[0]
        assert target.property_name == "size"

    def test_parse_size_without_size_keyword(self):
        """仅有 pt 单位时也应补充 size 修改类型"""
        intent = self.parser.parse("第3页20pt")
        assert intent.targets
        assert intent.targets[0].property_name == "size"
        assert intent.targets[0].property_value == "20"

    def test_parse_element_type_title(self):
        """测试目标元素类型 - 标题"""
        intent = self.parser.parse("修改标题的字体")
        assert len(intent.targets) > 0
        assert intent.targets[0].element_type == "title"

    def test_parse_element_type_text(self):
        """测试目标元素类型 - 正文"""
        intent = self.parser.parse("修改正文字体颜色")
        assert len(intent.targets) > 0
        assert intent.targets[0].element_type == "text"

    def test_parse_multiple_targets(self):
        """测试多个修改目标"""
        intent = self.parser.parse("修改第三页的字体与布局")
        assert len(intent.targets) >= 2
        property_names = {t.property_name for t in intent.targets}
        assert "font" in property_names
        assert "layout" in property_names

    def test_parse_complex_request(self):
        """测试复杂修改请求"""
        intent = self.parser.parse("把第2页标题改成微软雅黑，颜色改成红色")
        assert len(intent.targets) >= 2
        assert intent.targets[0].slide_number == 2

    def test_confidence_with_slide_number(self):
        """测试置信度 - 有幻灯片编号"""
        intent = self.parser.parse("修改第3页的字体为微软雅黑")
        assert intent.confidence >= 0.6

    def test_confidence_without_value(self):
        """测试置信度 - 没有具体值"""
        intent = self.parser.parse("修改第3页的字体")
        assert intent.confidence >= 0.3

    def test_confidence_no_targets(self):
        """测试置信度 - 无目标"""
        intent = self.parser.parse("你好")
        assert intent.confidence == 0.0

    def test_empty_input(self):
        """测试空输入"""
        intent = self.parser.parse("")
        assert len(intent.targets) == 0

    def test_font_extraction(self):
        """测试字体名称提取"""
        fonts = ["微软雅黑", "宋体", "黑体", "Arial", "Calibri"]
        for font in fonts:
            intent = self.parser.parse(f"改成{font}")
            found = any(t.property_value == font for t in intent.targets)
            assert found, f"未能提取字体：{font}"

    def test_color_extraction(self):
        """测试颜色提取"""
        colors = ["红色", "蓝色", "绿色", "black", "white"]
        for color in colors:
            intent = self.parser.parse(f"改成{color}")
            found = any(
                (t.property_value == color or t.property_value == color.lower())
                for t in intent.targets
            )
            assert found, f"未能提取颜色：{color}"

    @pytest.mark.parametrize(
        "text,expected",
        [
            ("把标题改成：新能源概览", "新能源概览"),
            ("把标题改为: 新能源概览", "新能源概览"),
            ("把标题改成 是：新能源概览", "新能源概览"),
            ("把标题改成 为：新能源概览", "新能源概览"),
        ],
    )
    def test_content_value_strips_leading_separators(self, text, expected):
        """替换内容不应把前导冒号或「为/是」带进标题正文。"""
        intent = self.parser.parse(text)
        content_targets = [t for t in intent.targets if t.property_name == "content"]
        assert content_targets
        assert content_targets[0].property_value == expected

    def test_parse_explicit_content_replacement(self):
        """「标题改为：内容」应识别为标题内容替换。"""
        intent = self.parser.parse("把第三页的标题改为：充电网络布局方案")
        assert intent.targets[0].slide_number == 3
        assert intent.targets[0].element_type == "title"
        assert intent.targets[0].property_name == "content"
        assert intent.targets[0].property_value == "充电网络布局方案"

    def test_parse_append_text(self):
        """「添加一句话：内容」应识别为追加正文。"""
        intent = self.parser.parse("给第四页添加一句话：本页为补充说明")
        target = intent.targets[0]
        assert target.slide_number == 4
        assert target.element_type == "text"
        assert target.property_name == "append_text"
        assert target.property_value == "本页为补充说明"

    def test_parse_background_is_not_text_color(self):
        """背景色修改不应退化成正文文字颜色修改。"""
        intent = self.parser.parse("把第六页的背景改为深蓝色")
        target = intent.targets[0]
        assert target.slide_number == 6
        assert target.property_name == "background"
        assert target.property_value == "深蓝色"

    def test_dark_color_takes_precedence_over_short_color(self):
        """「深蓝色」不能只提取成「蓝色」。"""
        intent = self.parser.parse("把第二页标题改成深蓝色")
        assert intent.targets[0].property_value == "深蓝色"

    def test_parse_relative_font_size(self):
        """放大/缩小应作为相对字号指令保留。"""
        intent = self.parser.parse("缩小第一页的标题字号")
        target = intent.targets[0]
        assert target.slide_number == 1
        assert target.element_type == "title"
        assert target.property_name == "size"
        assert target.property_value == "缩小"

    def test_parse_content_and_font_in_one_sentence(self):
        """同一句里的标题替换和字体修改应同时保留。"""
        intent = self.parser.parse("把第一页的标题改为：充电网络布局方案，字体改为宋体")
        by_property = {target.property_name: target for target in intent.targets}
        assert by_property["content"].property_value == "充电网络布局方案"
        assert by_property["content"].element_type == "title"
        assert by_property["font"].property_value == "宋体"
        assert "layout" not in by_property

    def test_parse_background_and_font_in_one_sentence(self):
        """背景色和标题字体应分别落到正确元素类型。"""
        intent = self.parser.parse("把第六页的背景改为深蓝色，标题字体改为宋体")
        by_property = {target.property_name: target for target in intent.targets}
        assert by_property["background"].element_type == "background"
        assert by_property["background"].property_value == "深蓝色"
        assert by_property["font"].element_type == "title"
        assert by_property["font"].property_value == "宋体"
        assert "color" not in by_property

    def test_element_types_are_unique(self):
        """同一句里重复提到的元素类型只保留一次。"""
        intent = self.parser.parse("第2页标题和标题字体改成微软雅黑")
        element_types = [t.element_type for t in intent.targets]
        assert len(element_types) == len(set(element_types))


class TestParseModifyIntentFunction:
    """测试 parse_modify_intent 函数"""

    def test_basic_parse(self):
        """测试基本解析"""
        intent = parse_modify_intent("修改第3页的字体为微软雅黑")
        assert isinstance(intent, ModifyIntent)
        assert len(intent.targets) > 0
        assert intent.targets[0].slide_number == 3


class TestFormatModifyIntent:
    """测试 format_modify_intent 函数"""

    def test_format_with_targets(self):
        """测试格式化有目标的意图"""
        intent = ModifyIntent(
            raw_text="test",
            targets=[
                ModifyTarget(slide_number=3, property_name="font", property_value="微软雅黑")
            ]
        )
        result = format_modify_intent(intent)
        assert "第3页" in result
        assert "font" in result

    def test_format_empty(self):
        """测试格式化空意图"""
        intent = ModifyIntent(raw_text="test", targets=[])
        result = format_modify_intent(intent)
        assert "未识别" in result

    def test_format_no_slide_number(self):
        """测试格式化无幻灯片编号"""
        intent = ModifyIntent(
            raw_text="test",
            targets=[
                ModifyTarget(property_name="font", property_value="微软雅黑")
            ]
        )
        result = format_modify_intent(intent)
        assert "所有页" in result


class TestModifyTarget:
    """测试 ModifyTarget 数据类"""

    def test_default_values(self):
        """测试默认值"""
        target = ModifyTarget()
        assert target.slide_number is None
        assert target.element_type is None
        assert target.property_name is None
        assert target.property_value is None

    def test_with_values(self):
        """测试带值"""
        target = ModifyTarget(
            slide_number=3,
            element_type="title",
            property_name="font",
            property_value="微软雅黑"
        )
        assert target.slide_number == 3
        assert target.element_type == "title"
        assert target.property_name == "font"
        assert target.property_value == "微软雅黑"


class TestChineseNumeralHelper:
    """中文数字换算的防御性路径"""

    def test_invalid_character_returns_none(self):
        assert ModifyIntentParser._chinese_to_int("三abc") is None


class TestConfidenceDefensivePaths:
    """置信度计算的防御性分支"""

    def test_no_targets_scores_zero(self):
        intent = ModifyIntent(raw_text="x")
        assert ModifyIntentParser()._calculate_confidence(intent) == 0.0

    def test_targets_without_property_or_value(self):
        intent = ModifyIntent(raw_text="x", targets=[ModifyTarget(slide_number=1)])
        assert ModifyIntentParser()._calculate_confidence(intent) == 0.3
