"""共享的富文本安全校验与内联脚本序列化。

所有接收富文本、自定义名称的接口统一调用这里的实现，避免各接口各自维护
一份正则导致检测口径漂移。
"""

from __future__ import annotations

import json
import re
from typing import Any


# XSS 只匹配明确的标签/协议/事件属性 payload，避免误伤代码生成场景中
# 正常的 select/delete/eval/document 等业务词汇。
XSS_PATTERNS = [
    r"<\s*script",
    r"<\s*/\s*script",
    r"javascript\s*:",
    r"\bon(error|load|click|mouse\w*|focus|blur|change|submit|key\w*)\s*=",
    # 标签内的任意事件属性（如 <details ontoggle=>、<body onpageshow=>），
    # 要求事件名前有空白，避免误伤 data-online / class="online=true"。
    r"<[^>]*\s+on[a-z]{2,}\s*=",
    r"<\s*iframe",
    r"<\s*object",
    r"<\s*embed",
    r"<\s*form",
    r"<\s*input[^>]*type\s*=\s*[\"']?file[\"']?",
    r"<\s*img[^>]+onerror\s*=",
    r"<\s*svg[^>]+onload\s*=",
]

XSS_REGEXES = [re.compile(pattern, re.IGNORECASE) for pattern in XSS_PATTERNS]


def find_xss(text: str) -> str | None:
    """返回命中的 XSS 正则；安全时返回 None。"""
    if not isinstance(text, str):
        return None
    for regex in XSS_REGEXES:
        if regex.search(text):
            return regex.pattern
    return None


def contains_xss(text: str) -> bool:
    """判断文本是否包含明确的 XSS payload。"""
    return find_xss(text) is not None


def assert_safe_text(text: str, *, field: str = "内容") -> str:
    """文本包含 XSS payload 时抛出 ValueError，否则原样返回。"""
    if contains_xss(text):
        raise ValueError(f"{field}包含不安全的 HTML/脚本内容")
    return text


def assert_safe_payload(value: Any, *, field: str = "请求") -> Any:
    """递归校验字典/列表中的字符串值（含键名），命中时抛出 ValueError。"""
    if isinstance(value, str):
        assert_safe_text(value, field=field)
    elif isinstance(value, dict):
        for key, item in value.items():
            assert_safe_payload(key, field=field)
            assert_safe_payload(item, field=field)
    elif isinstance(value, (list, tuple)):
        for item in value:
            assert_safe_payload(item, field=field)
    return value


def json_for_inline_script(value: Any) -> str:
    """把数据序列化为可安全内联进 <script> 的 JSON。

    转义 ``<`` 可同时消除 ``</script>`` 截断与 ``<!--`` 注释绕过，
    其余 JSON 语义保持不变。
    """
    return json.dumps(value, ensure_ascii=False).replace("<", "\\u003c")
