"""任务队列可见性与超时清理的行为回归。"""

from datetime import datetime, timedelta

import pytest
from sqlalchemy import select
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

from app.api.v1 import task_queue
from app.models.base import Base
from app.models.task import Task
from app.models.unified_state import TaskEvent
from app.models.user import User
from app.services.unified_state_service import create_task, transition_task


@pytest.fixture
async def db():
    engine = create_async_engine("sqlite+aiosqlite:///:memory:")
    async with engine.begin() as connection:
        await connection.run_sync(Base.metadata.create_all)
    factory = async_sessionmaker(engine, expire_on_commit=False)
    async with factory() as session:
        yield session
    await engine.dispose()


async def _seed_user(db, user_id: int = 7):
    db.add(User(id=user_id, username=f"u{user_id}", email=f"u{user_id}@example.com", hashed_password="x"))
    await db.commit()


@pytest.mark.asyncio
async def test_internal_checkpoint_tasks_are_hidden_from_queue(db):
    await _seed_user(db)
    await create_task(db, 7, "agent_model_context", task_id="ctx-1")
    await create_task(db, 7, "agent_graph", task_id="graph-1")
    await create_task(db, 7, "ppt_generation", task_id="ppt-1")
    await db.commit()

    response = await task_queue.list_tasks(1, 50, None, None, {"sub": "7"}, db)

    assert response.total == 1
    assert [task.task_id for task in response.tasks] == ["ppt-1"]


@pytest.mark.asyncio
async def test_stale_pending_queue_task_is_marked_failed_once(db):
    await _seed_user(db)
    task = await create_task(db, 7, "ppt_generation", task_id="stale-1")
    stale_time = datetime.utcnow() - timedelta(seconds=task_queue.STALE_PENDING_SECONDS + 60)
    task.created_at = stale_time
    task.updated_at = stale_time
    await db.commit()

    response = await task_queue.list_tasks(1, 50, None, None, {"sub": "7"}, db)

    assert [item.status for item in response.tasks] == ["timeout"]
    assert "等待超时" in (response.tasks[0].error_message or "")
    stored = await db.get(Task, task.id)
    assert stored.status == "timeout"
    event_types = (await db.scalars(
        select(TaskEvent.event_type).where(TaskEvent.task_id == task.task_id)
    )).all()
    assert "task.timeout" in event_types


@pytest.mark.asyncio
async def test_stale_pending_timeout_task_can_be_retried(db, monkeypatch):
    await _seed_user(db)
    task = await create_task(db, 7, "ppt_generation", task_id="stale-retry-1")
    stale_time = datetime.utcnow() - timedelta(seconds=task_queue.STALE_PENDING_SECONDS + 60)
    task.created_at = stale_time
    task.updated_at = stale_time
    await db.commit()

    await task_queue.list_tasks(1, 50, None, None, {"sub": "7"}, db)

    sent = {}

    def fake_send_task(name, **kwargs):
        sent["name"] = name
        sent["kwargs"] = kwargs
        return type("Result", (), {"id": "new-celery-id"})()

    monkeypatch.setattr(task_queue.celery_app, "send_task", fake_send_task)
    response = await task_queue.retry_task(task.task_id, {"sub": "7"}, db)

    assert response.status == "pending"
    assert sent["name"] == "app.tasks.ppt_tasks.generate_ppt"
    stored = await db.get(Task, task.id)
    assert stored.status == "pending"
    assert stored.celery_task_id == "new-celery-id"


@pytest.mark.asyncio
async def test_fresh_pending_task_is_not_touched(db):
    await _seed_user(db)
    await create_task(db, 7, "code_generate", task_id="fresh-1")
    await db.commit()

    response = await task_queue.list_tasks(1, 50, None, None, {"sub": "7"}, db)

    assert [item.status for item in response.tasks] == ["pending"]


@pytest.mark.asyncio
async def test_pending_retrying_task_is_not_treated_as_stale(db):
    await _seed_user(db)
    task = await create_task(db, 7, "ppt_generation", task_id="retry-1")
    await transition_task(db, task.task_id, 7, "retrying")
    old_time = datetime.utcnow() - timedelta(hours=8)
    task.updated_at = old_time
    await db.commit()

    response = await task_queue.list_tasks(1, 50, None, None, {"sub": "7"}, db)

    assert [item.status for item in response.tasks] == ["retrying"]


def test_persisted_ppt_generation_type_is_retryable():
    assert task_queue.PERSISTED_TASK_NAMES["ppt_generation"] == "app.tasks.ppt_tasks.generate_ppt"
    assert task_queue._build_task_kwargs("ppt_generation", "t1", 1, {"title": "x"}) == {
        "task_id": "t1",
        "user_id": 1,
        "request_data": {"title": "x"},
    }


def test_task_title_prefers_business_subject_over_identifier():
    task = type("TaskRecord", (), {
        "params": {"request_data": {"title": "季度经营复盘"}},
    })()
    assert task_queue._task_title(task) == "季度经营复盘"


def test_task_title_is_empty_without_business_subject():
    task = type("TaskRecord", (), {"params": {}})()
    assert task_queue._task_title(task) == ""
