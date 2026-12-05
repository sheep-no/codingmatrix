"""Shared sanitizer and inline-script serialization regressions."""

import json

import pytest

from app.utils.sanitize import (
    assert_safe_payload,
    assert_safe_text,
    contains_xss,
    json_for_inline_script,
)


@pytest.mark.parametrize(
    "payload",
    (
        "<details open ontoggle=alert(1)>",
        "<body onpageshow=alert(1)>",
        "<svg/onload=alert(1)>",
        "<img src=x onerror=alert(1)>",
        "javascript:alert(1)",
        '<iframe srcdoc="<script>alert(1)</script>">',
    ),
)
def test_contains_xss_covers_event_and_tag_payloads(payload):
    assert contains_xss(payload) is True


def test_safe_text_passes_and_unsafe_raises():
    assert assert_safe_text("普通 Markdown 内容") == "普通 Markdown 内容"
    with pytest.raises(ValueError, match="不安全的 HTML"):
        assert_safe_text("<details open ontoggle=alert(1)>", field="Skill 内容")


def test_payload_scan_walks_keys_and_nested_values():
    with pytest.raises(ValueError):
        assert_safe_payload({"outer": [{"<body onpageshow=alert(1)>": "ok"}]})


def test_inline_script_json_escapes_lt():
    rendered = json_for_inline_script(
        [{"title": "</script><img src=x onerror=alert(1)>"}]
    )

    assert "<" not in rendered
    assert "\\u003c/script" in rendered
    assert json.loads(rendered) == [{"title": "</script><img src=x onerror=alert(1)>"}]
