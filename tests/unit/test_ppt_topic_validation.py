"""Topic validation must reject key-mash without blocking real short topics."""

import pytest

from app.utils.pptx.topic_validation import is_meaningful_ppt_topic


@pytest.mark.parametrize(
    "topic",
    [
        "主题",
        "季度复盘",
        "普通主题",
        "游戏 AI 应用",
        "一份 4 页的 Python 入门培训 PPT",
        "定期复盘\n\n模板风格：现代\n幻灯片数量：8页",
        "季度复盘与下季度经营重点",
    ],
)
def test_meaningful_topics_are_accepted(topic):
    assert is_meaningful_ppt_topic(topic) is True


@pytest.mark.parametrize(
    "topic",
    [
        "asdf",
        "qwerty",
        "asdf qwer zxcv 无意义内容测试",
    ],
)
def test_keyboard_mash_topics_are_rejected(topic):
    assert is_meaningful_ppt_topic(topic) is False
