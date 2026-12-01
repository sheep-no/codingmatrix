"""反模式判定共享规则的契约。"""

import pytest

from app.agent.anti_pattern import (
    ANTI_PATTERN_MAX_SUCCESS_RATE,
    ANTI_PATTERN_MIN_FAILURES,
    is_anti_pattern,
)


@pytest.mark.parametrize(
    ("failed_count", "success_rate", "expected"),
    [
        (3, 0.2, True),
        (5, 0.29, True),
        (2, 0.0, False),
        (5, 0.3, False),
        (5, 0.9, False),
        (0, 1.0, False),
    ],
)
def test_default_threshold(failed_count, success_rate, expected):
    assert is_anti_pattern(failed_count, success_rate) is expected


def test_custom_threshold_overrides_min_failures():
    assert is_anti_pattern(1, 0.1, threshold=1) is True
    assert is_anti_pattern(1, 0.1) is False


def test_rule_constants_match_documented_policy():
    assert (ANTI_PATTERN_MIN_FAILURES, ANTI_PATTERN_MAX_SUCCESS_RATE) == (3, 0.3)
