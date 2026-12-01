"""反模式判定的单一权威规则。

feedback_learner.FixPattern 与 fix_pattern_cache.FixPattern 是两种不同的
领域对象（学习记录 vs 签名缓存条目），但都用同一套「失败足够多且成功率过低」
判定来排除反模式。规则集中到此，避免阈值在两处漂移。
"""

from __future__ import annotations

# 进入反模式所需的累计失败次数下限与成功率上限。
ANTI_PATTERN_MIN_FAILURES = 3
ANTI_PATTERN_MAX_SUCCESS_RATE = 0.3


def is_anti_pattern(
    failed_count: int,
    success_rate: float,
    threshold: int = ANTI_PATTERN_MIN_FAILURES,
) -> bool:
    """失败次数达到阈值且成功率低于上限时视为反模式。"""
    return failed_count >= threshold and success_rate < ANTI_PATTERN_MAX_SUCCESS_RATE
