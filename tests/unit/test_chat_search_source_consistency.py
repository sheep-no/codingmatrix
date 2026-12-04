"""联网检索来源与回答一致性兜底。"""

import pytest

import app.api.v1.Aicode as Aicode


SOURCES = [
    {
        "title": "2026年11月28日新闻摘要",
        "url": "https://remoshuang.com/daily/2026-11-28",
        "snippet": "全国首批首家！商汤大装置获Token工厂",
    },
    {
        "title": "科技快讯",
        "url": "https://example.test/tech",
        "snippet": "示例科技新闻",
    },
]


def test_denial_with_sources_appends_source_list():
    answer = "在2026年11月28日这一天，没有找到特别突出的科技新闻报道。"

    result = Aicode.augment_answer_with_sources(answer, SOURCES)

    assert "回答称未找到结果" in result
    assert "https://remoshuang.com/daily/2026-11-28" in result
    assert "本次联网检索已返回以下来源" in result


def test_uncited_answer_with_sources_appends_source_list():
    answer = "今天科技领域整体平稳。"

    result = Aicode.augment_answer_with_sources(answer, SOURCES)

    assert "本次联网检索已返回以下来源" in result
    assert SOURCES[0]["url"] in result
    assert "回答称未找到结果" not in result


def test_cited_answer_is_left_unchanged():
    answer = "今天有科技新闻，详见 https://remoshuang.com/daily/2026-11-28 。"

    assert Aicode.augment_answer_with_sources(answer, SOURCES) == answer


def test_cited_but_denying_answer_is_still_augmented():
    answer = (
        "基于搜索结果，无法提供具体科技新闻。"
        "参考 https://remoshuang.com/daily/2026-11-28 。"
    )

    result = Aicode.augment_answer_with_sources(answer, SOURCES)

    assert "本次联网检索已返回以下来源" in result
    assert "回答称未找到结果" in result


def test_augmented_sources_include_snippet_facts():
    result = Aicode.augment_answer_with_sources("无法提供相关新闻。", SOURCES)

    assert "商汤大装置获Token工厂" in result


def test_partial_caveat_with_citation_is_not_flagged_as_denial():
    answer = "公开信息缺乏细节，但据 https://remoshuang.com/daily/2026-11-28 报道，当天有科技新闻。"

    assert Aicode.augment_answer_with_sources(answer, SOURCES) == answer


def test_no_sources_leaves_answer_unchanged():
    answer = "没有找到相关报道。"

    assert Aicode.augment_answer_with_sources(answer, []) == answer


def test_non_link_sources_are_ignored():
    answer = "没有找到相关报道。"
    sources = [{"kind": "file", "title": "附件.pdf"}]

    assert Aicode.augment_answer_with_sources(answer, sources) == answer


def test_empty_answer_is_not_augmented():
    assert Aicode.augment_answer_with_sources("   ", SOURCES) == "   "


def test_low_relevance_sources_use_softer_warning():
    answer = "没有找到与上海天气相关的报道。"
    sources = [
        {"title": "12月2日历史上的今天", "url": "https://example.test/history", "snippet": "历史上的今天"},
    ]

    result = Aicode.augment_answer_with_sources(
        answer, sources, "请联网搜索：2026年12月2日上海天气"
    )

    assert "检索结果相关性较低，仅供参考" in result
    assert "请以来源内容为准" not in result


def test_relevant_sources_keep_verification_warning():
    answer = "没有找到相关报道。"

    result = Aicode.augment_answer_with_sources(
        answer,
        SOURCES,
        "2026年11月28日科技新闻",
    )

    assert "请核对来源内容" in result


def test_unsourced_search_replaces_invented_media_attribution():
    answer = (
        "第 1 轮搜索未获得有效结果，将使用已有资料回答。\n"
        "2026年12月5日 全球AI大会推出国际AI伦理标准，据 TechCrunch 报道。"
    )

    result = Aicode.guard_unsourced_answer(answer, True, [])

    assert "未检索到相关内容" in result
    assert "TechCrunch" not in result
    assert "2026年12月5日" not in result


def test_unsourced_search_keeps_honest_no_result_answer():
    answer = "未检索到相关内容，当前没有可核验的新闻来源。"

    assert Aicode.guard_unsourced_answer(answer, True, []) == answer


def test_unsourced_guard_is_noop_with_web_sources_or_without_search():
    answer = "据 TechCrunch 报道，某公司发布了新模型 https://example.test/a 。"
    sources = [{"title": "t", "url": "https://example.test/a", "snippet": "s"}]

    assert Aicode.guard_unsourced_answer(answer, True, sources) == answer
    assert Aicode.guard_unsourced_answer(answer, False, []) == answer
