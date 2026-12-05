"""orchestrator_progress 未覆盖分支补测。"""

import json
import time

from app.agent.orchestrator_progress import CostTracker, ProgressMixin


class _Reporter(ProgressMixin):
    def __init__(self, cost_tracker=None):
        self.callback = None
        self.generated_files = []
        if cost_tracker is not None:
            self.cost_tracker = cost_tracker


class _Bare(ProgressMixin):
    pass


def test_update_phase_sets_current_phase():
    reporter = _Reporter()
    reporter._update_phase("generating")
    assert reporter._current_phase == "generating"


def test_track_task_reuses_existing_pool():
    reporter = _Reporter()
    reporter._pending_tasks = set()

    class _Task:
        def add_done_callback(self, cb):
            pass

    task = _Task()
    reporter._track_task(task)
    assert reporter._pending_tasks == {task}


def test_on_task_done_without_pool_is_noop():
    class _Task:
        cancelled = lambda self: False
        exception = lambda self: None

    _Reporter()._on_task_done(_Task())


def test_report_progress_without_start_time_and_out_of_range():
    events = []
    reporter = _Reporter()
    reporter._start_time = 0
    reporter._current_phase = "phase"
    reporter.callback = events.append

    reporter._report_progress("step", 0, 0)
    reporter._report_progress("step", 5, 5)

    assert json.loads(events[0])["percentage"] == 0.0
    assert json.loads(events[1])["percentage"] == 100.0


def test_report_progress_with_start_time_skips_eta_at_final_step():
    events = []
    reporter = _Reporter()
    reporter._start_time = time.time() - 10
    reporter._current_phase = "phase"
    reporter.callback = events.append

    reporter._report_progress("step", 5, 5)

    payload = json.loads(events[0])
    assert payload["elapsed_seconds"] > 0
    assert payload["eta_seconds"] == 0


def test_report_progress_emits_weighted_overall_progress():
    events = []
    reporter = _Reporter()
    reporter._start_time = time.time() - 10
    reporter._current_phase = "phase"
    reporter.callback = events.append

    # 文件生成阶段应占据整体进度的大头，而不是直接复用阶段内 50%。
    reporter._report_progress("generating_file", 1, 2)
    payload = json.loads(events[0])

    assert payload["percentage"] == 50.0
    assert payload["overall_percentage"] > 50.0


def test_overall_progress_is_monotonic_even_when_stage_restarts():
    reporter = _Reporter()
    reporter._start_time = time.time()
    reporter._current_phase = "phase"
    reporter.callback = lambda _raw: None

    reporter._report_progress("generating_file", 5, 6)
    first = reporter._overall_high_water
    # 新阶段的分母变化会让原始 percentage 回落，整体进度必须保持高水位。
    reporter._report_progress("integrity_validated", 1, 3)

    assert reporter._overall_high_water >= first


def test_eta_uses_current_step_rate_instead_of_global_elapsed():
    events = []
    reporter = _Reporter()
    reporter._start_time = time.time() - 600
    reporter._current_phase = "phase"
    reporter.callback = events.append

    # 单个步骤内部推进一半，说明该步骤剩余时间约等于已用时间；
    # 全局耗时 600s 不应被直接当作该步骤速率。
    reporter._report_progress("generating_file", 1, 4)
    reporter._progress_tracks["generating_file"]["start_time"] = time.time() - 10
    reporter._report_progress("generating_file", 2, 4)

    payload = json.loads(events[-1])
    assert 0 < payload["eta_seconds"] < 100


def test_emit_event_swallows_callback_failure():
    reporter = _Reporter()
    reporter.callback = lambda payload: (_ for _ in ()).throw(RuntimeError("emit boom"))

    reporter._report_warning("warn")


def test_report_current_cost_without_tracker_returns_none():
    assert _Reporter()._report_current_cost() is None


def test_report_current_cost_emits_cost_update():
    events = []
    reporter = _Reporter(cost_tracker=CostTracker())
    reporter.callback = events.append

    summary = reporter._report_current_cost()

    assert summary is not None
    assert json.loads(events[0])["type"] == "cost_update"


def test_report_final_metrics_without_start_time_returns_none():
    assert _Bare()._report_final_metrics() is None


def test_report_final_metrics_without_cost_tracker():
    reporter = _Reporter()
    reporter._start_time = time.time()

    metrics = reporter._report_final_metrics()

    assert metrics["llm_calls"] == 0
    assert "cost" not in metrics


def test_report_final_metrics_includes_counts():
    events = []
    reporter = _Reporter(cost_tracker=CostTracker())
    reporter.callback = events.append
    reporter._start_time = time.time() - 60
    reporter.generated_files = ["a.py", "b.py"]

    metrics = reporter._report_final_metrics()

    assert metrics["files_generated"] == 2
    assert metrics["files_per_minute"] == 2.0
    assert "cost" in metrics
    assert json.loads(events[0])["type"] == "performance_metrics"


def test_estimate_complexity_classifies_file_sizes():
    large = ProgressMixin._estimate_complexity("\n".join(["x = 1"] * 501), "py")
    medium = ProgressMixin._estimate_complexity("\n".join(["x = 1"] * 201), "py")
    small = ProgressMixin._estimate_complexity("\n".join(["x = 1"] * 51), "py")

    assert large["score"] == 3
    assert "large_file" in large["factors"]
    assert medium["score"] == 2
    assert "medium_file" in medium["factors"]
    assert small["score"] == 1
    assert "small_file" in small["factors"]


def test_estimate_complexity_detects_deep_nesting_and_many_definitions():
    content = "\n".join(" " * 20 + "x = 1" for _ in range(60))
    content += "\n" + "\n".join(f"def f{index}():" for index in range(21))

    result = ProgressMixin._estimate_complexity(content, "py")

    assert "deep_nesting" in result["factors"]
    assert "many_definitions" in result["factors"]
    assert "small_file" in result["factors"]
    assert result["level"] == "high"


def test_estimate_complexity_medium_level():
    content = "\n".join("x = 1" for _ in range(501))
    assert ProgressMixin._estimate_complexity(content, "py")["level"] == "medium"


def test_estimate_complexity_with_comments_skips_low_comment_factor():
    content = "\n".join(["# comment"] * 60)
    result = ProgressMixin._estimate_complexity(content, "py")
    assert "low_comments" not in result["factors"]


def test_humanize_size_supports_terabytes():
    assert ProgressMixin._humanize_size(1024**4) == "1.0 TB"


def test_generation_steps_switch_phase_to_generating():
    events = []
    reporter = _Reporter()
    reporter._start_time = time.time() - 10
    reporter._current_phase = "analyzing"
    reporter.callback = events.append

    reporter._report_progress("generating_file", 1, 4)
    reporter._report_progress("file_generated", 2, 4)

    assert [json.loads(raw)["phase"] for raw in events] == ["generating", "generating"]


def test_file_generation_steps_fill_weighted_bucket():
    reporter = _Reporter()
    reporter._start_time = time.time()
    reporter.callback = lambda _raw: None

    # 文件生成阶段从 46% 起步，推进时不应继续停在依赖图阶段的 44%。
    reporter._report_progress("generating_file", 0, 4)
    start = reporter._overall_high_water
    reporter._report_progress("file_generated", 2, 4)
    middle = reporter._overall_high_water

    assert start == 46.0
    assert middle > start
