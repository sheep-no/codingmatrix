"""回归测试：Agent 生成任务的 token 用量必须落库并按模型归集。"""

import pytest

from app.api.v1.AiProjectCode import record_agent_token_usage


class _FakeDb:
    def __init__(self, fail_commit=False):
        self.added = []
        self.committed = False
        self.rolled_back = False
        self.fail_commit = fail_commit

    def add(self, obj):
        self.added.append(obj)

    async def commit(self):
        if self.fail_commit:
            raise RuntimeError("commit boom")
        self.committed = True

    async def rollback(self):
        self.rolled_back = True


@pytest.mark.asyncio
async def test_records_per_model_tokens_from_cost_summary():
    db = _FakeDb()
    result = {
        "cost": {
            "total_tokens": 300,
            "prompt_tokens": 200,
            "completion_tokens": 100,
            "model_tokens": {
                "model-a": {"prompt": 120, "completion": 60},
                "model-b": {"prompt": 80, "completion": 40},
            },
        }
    }

    await record_agent_token_usage(db, 2, "sess-1", result)

    assert db.committed is True
    assert [(row.model, row.token_usage) for row in db.added] == [
        ("model-a", 180),
        ("model-b", 120),
    ]
    assert all(row.user_id == 2 and row.session_id == "sess-1" for row in db.added)


@pytest.mark.asyncio
async def test_falls_back_to_total_and_models_used_without_model_tokens():
    db = _FakeDb()
    result = {
        "models_used": {"backend": "solo-model"},
        "cost": {"total_tokens": 50, "prompt_tokens": 30, "completion_tokens": 20},
    }

    await record_agent_token_usage(db, 3, "sess-2", result)

    assert len(db.added) == 1
    row = db.added[0]
    assert row.model == "solo-model"
    assert (row.prompt_tokens, row.completion_tokens, row.token_usage) == (30, 20, 50)


@pytest.mark.asyncio
async def test_skips_when_no_usage():
    db = _FakeDb()

    await record_agent_token_usage(db, 1, "sess", {"success": True})

    assert db.added == []
    assert db.committed is False


@pytest.mark.asyncio
async def test_swallows_commit_failure_and_rolls_back():
    db = _FakeDb(fail_commit=True)

    await record_agent_token_usage(
        db, 1, "sess",
        {"cost": {"total_tokens": 10, "model_tokens": {"m": {"prompt": 5, "completion": 5}}}},
    )

    assert db.rolled_back is True


@pytest.mark.asyncio
async def test_no_db_is_noop():
    await record_agent_token_usage(None, 1, "sess", {"cost": {"total_tokens": 1}})
