"""基础设施失败不算跑满矩阵。"""

from types import SimpleNamespace

from app.agent.evaluation_matrix import (
    EvaluationCase,
    EvaluationRecord,
    build_report,
)
from tests.manual.run_core_evaluation_matrix import (
    _failed_record,
    _would_overwrite_completed,
    _would_overwrite_successful_detail,
)


def _passing(case_id: str) -> EvaluationRecord:
    return EvaluationRecord(
        case_id, True, True, True, True, True, True, True, True, 1, 1.0,
    )


def _infra(case_id: str) -> EvaluationRecord:
    return EvaluationRecord(
        case_id, False, False, False, False, False, False, False, False, 0, 0.02,
        evaluation_status="evaluation_infrastructure_failure",
    )


def test_matrix_is_incomplete_when_records_exist_but_infrastructure_failed():
    cases = [
        EvaluationCase("a", "python", "fastapi", "", ("main.py",)),
        EvaluationCase("b", "python", "fastapi", "", ("main.py",)),
    ]

    report = build_report([_passing("a"), _infra("b")], cases=cases)

    assert report.matrix_complete is False
    assert report.target_met is False
    assert report.core_summary.excluded == 1


def test_matrix_is_complete_when_every_case_completed():
    cases = [
        EvaluationCase("a", "python", "fastapi", "", ("main.py",)),
        EvaluationCase("b", "python", "fastapi", "", ("main.py",)),
    ]

    report = build_report([_passing("a"), _passing("b")], cases=cases)

    assert report.matrix_complete is True


def test_runner_exception_records_are_infrastructure_failures():
    """传输/运行器异常不得被当成质量失败计入通过率。"""
    record = _failed_record(SimpleNamespace(case_id="a", strategy="traditional", file_scale="single"), 0.01)

    assert record["evaluation_status"] == "evaluation_infrastructure_failure"


def test_failed_rerun_cannot_overwrite_completed_record():
    existing = {"evaluation_status": "completed", "case_id": "a"}
    failed = _failed_record(SimpleNamespace(case_id="a", strategy="traditional", file_scale="single"), 0.01)

    assert _would_overwrite_completed(existing, failed) is True
    assert _would_overwrite_completed(failed, failed) is False


def test_failed_rerun_cannot_overwrite_successful_detail():
    successful = {"success": True, "case_id": "a"}
    failed = {"success": False, "case_id": "a"}

    assert _would_overwrite_successful_detail(successful, failed) is True
    assert _would_overwrite_successful_detail(failed, successful) is False


def test_infrastructure_exception_classification():
    """网络/超时/鉴权是基础设施失败；工具链 bug 必须上抛，不能被吞。"""
    import subprocess

    import httpx

    from tests.manual import run_core_evaluation_matrix as runner

    assert runner._is_infrastructure_exception(httpx.ConnectError("x")) is True
    assert runner._is_infrastructure_exception(TimeoutError()) is True
    assert runner._is_infrastructure_exception(subprocess.TimeoutExpired("cmd", 1)) is True
    assert runner._is_infrastructure_exception(runner.EvaluationAuthError("auth")) is True
    # 工具链自身缺陷一律不计入基础设施失败。
    assert runner._is_infrastructure_exception(KeyError("token_count")) is False
    assert runner._is_infrastructure_exception(TypeError("bad payload")) is False
    assert runner._is_infrastructure_exception(ZeroDivisionError()) is False


def test_main_reraises_toolchain_bug_but_records_transport_failure(tmp_path, monkeypatch):
    """runner 只吞传输类异常，工具链 bug 必须冒泡暴露。"""
    import httpx
    import pytest

    from tests.manual import run_core_evaluation_matrix as runner

    case_id = runner.FIXED_EVALUATION_MATRIX[0].case_id
    monkeypatch.setattr(runner, "configure_secret_key", lambda *_a, **_k: None)
    monkeypatch.setattr(runner, "probe_authentication", lambda *_a, **_k: None)
    monkeypatch.setattr(runner, "create_access_token", lambda **_k: "token")
    monkeypatch.setattr(runner, "_read_json", lambda path, default: default)
    monkeypatch.setattr(runner, "_write_json", lambda *_a, **_k: None)
    monkeypatch.setattr(runner.sys, "argv", [
        "runner", "--case-id", case_id,
        "--records", str(tmp_path / "r.json"),
        "--details", str(tmp_path / "d.json"),
    ])

    monkeypatch.setattr(runner, "run_case", lambda *_a, **_k: (_ for _ in ()).throw(KeyError("boom")))
    with pytest.raises(KeyError):
        runner.main()

    monkeypatch.setattr(
        runner, "run_case",
        lambda *_a, **_k: (_ for _ in ()).throw(httpx.ConnectError("down")),
    )
    assert runner.main() == 1
