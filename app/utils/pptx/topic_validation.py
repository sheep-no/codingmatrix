"""Heuristics that reject keyboard-mash PPT topics before generation."""

import re

_LATIN_TOKEN = re.compile(r"[A-Za-z]+")
_CJK_CHAR = re.compile(r"[\u4e00-\u9fff]")

# 键盘相邻键位组成的常见乱码串；仅命中这些串时才结合其它信号判定主题无效。
_KEYBOARD_MASH = {
    "asdf", "asdfg", "asdfgh", "sdfg", "dfgh", "fghj", "ghjk",
    "qwer", "qwert", "qwerty", "wert", "erty", "rtyu", "tyui",
    "zxcv", "zxcvb", "zxcvbn", "xcvb", "cvbn", "vbnm",
}

# 泛化词本身不构成主题信息，去掉它们后仍有中文内容才视为有效主题。
_META_CJK_WORDS = (
    "无意义", "没有意义", "随便", "测试", "内容", "东西", "一些",
    "这个", "那个", "什么", "不知道", "试试", "主题", "演示", "文稿",
)

# 前端会把表单选项拼进 prompt，这些脚手架行不构成主题语义。
_PROMPT_SCAFFOLD = re.compile(
    r"^(?:模板风格|幻灯片数量|特殊要求)\s*[:：].*$",
    re.MULTILINE,
)


def _is_keyboard_mash(token: str) -> bool:
    lowered = token.lower()
    if lowered in _KEYBOARD_MASH:
        return True
    # 全辅音且长度较长，基本是键位乱敲。
    return len(lowered) >= 4 and not any(char in "aeiouy" for char in lowered)


def _cjk_content_length(text: str) -> int:
    stripped = _PROMPT_SCAFFOLD.sub("", text)
    for word in _META_CJK_WORDS:
        stripped = stripped.replace(word, "")
    return len(_CJK_CHAR.findall(stripped))


def is_meaningful_ppt_topic(text: str) -> bool:
    """Reject topics that are only keyboard mash or content-free filler.

    Chinese topics are always accepted here; the check only engages when the
    input contains obvious key-mash tokens and no other semantic signal.
    """
    content = str(text or "").strip()
    if not content:
        return False
    tokens = _LATIN_TOKEN.findall(content)
    mash_tokens = [token for token in tokens if _is_keyboard_mash(token)]
    if not mash_tokens:
        return True
    meaningful_latin = [
        token for token in tokens
        if token not in mash_tokens and len(token) >= 3
    ]
    return bool(meaningful_latin) or _cjk_content_length(content) >= 2
