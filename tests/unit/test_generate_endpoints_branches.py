"""Branch coverage for app/api/v1/ai_agent/generate_endpoints.py."""

import asyncio
import json
from datetime import datetime, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock

import pytest
from fastapi import HTTPException

from app.api.v1.ai_agent import generate_endpoints as endpoints
from app.schema.codeRequest import AgentConfig, GenerateRequest


class _Request:
    def __init__(self, disconnected=False, exc=None):
        self._disconnected = disconnected
        self._exc = exc
        self.calls = 0

    async def is_disconnected(self):
        self.calls += 1
        if self._exc is not None:
            raise self._exc
        return self._disconnected


def _result(value=None, *, rowcount=0):
    return SimpleNamespace(
        scalar=lambda: value,
        scalar_one_or_none=lambda: value,
        rowcount=rowcount,
    )


def _db(*results):
    remaining = list(results)

    async def _execute(*_a, **_k):
        return remaining.pop(0) if remaining else _result(None)

    return SimpleNamespace(
        execute=AsyncMock(side_effect=_execute),
        add=MagicMock(),
        commit=AsyncMock(),
        refresh=AsyncMock(),
        rollback=AsyncMock(),
    )


GENERATED = {
    "validation": {"runnable": True},
    "total_files_created": 3,
    "steps": [{"name": "gen"}],
    "success": True,
}


def _patch_generate(monkeypatch, result=None):
    monkeypatch.setattr(
        endpoints, "OrchestratorAgent",
        lambda **_: SimpleNamespace(
            generate=AsyncMock(return_value=dict(result or GENERATED))
        ),
    )
    monkeypatch.setattr(endpoints, "run_workflow", AsyncMock(return_value="state"))
    monkeypatch.setattr(
        endpoints, "get_legacy_result", lambda state: dict(result or GENERATED)
    )


def _generate_request(**overrides):
    values = {"requirement": "build a tool", "session_id": "project_1"}
    values.update(overrides)
    return GenerateRequest(**values)


@pytest.mark.asyncio
async def test_generate_success(monkeypatch):
    _patch_generate(monkeypatch)
    response = await endpoints.generate_project(
        _generate_request(), {"sub": "42"}, _Request(), object()
    )
    assert response.success is True
    assert response.total_files_created == 3
    assert response.session_id == "project_1"


@pytest.mark.asyncio
async def test_generate_without_session_id_generates_and_returns_one(monkeypatch):
    captured = {}

    async def _generate(**kwargs):
        captured["requirement"] = kwargs.get("requirement")
        return dict(GENERATED)

    monkeypatch.setattr(
        endpoints,
        "OrchestratorAgent",
        lambda **_: SimpleNamespace(generate=_generate),
    )

    def _build(_name, _endpoint, handler):
        captured["handler"] = handler
        return SimpleNamespace(handler=handler)

    monkeypatch.setattr(endpoints, "build_legacy_workflow", _build)

    async def _run_workflow(workflow, **kwargs):
        captured["workflow_session_id"] = kwargs.get("session_id")
        await captured["handler"](None)
        return "state"

    monkeypatch.setattr(endpoints, "run_workflow", _run_workflow)
    monkeypatch.setattr(endpoints, "get_legacy_result", lambda state: dict(GENERATED))

    response = await endpoints.generate_project(
        GenerateRequest(requirement="build a tool"),
        {"sub": "42"},
        _Request(),
        object(),
    )

    assert response.success is True
    assert response.session_id
    assert captured["requirement"] == "build a tool"
    assert captured["workflow_session_id"] == response.session_id


@pytest.mark.asyncio
async def test_generate_disconnect_sets_cancel_event(monkeypatch):
    _patch_generate(monkeypatch)

    async def _run(*_a, **_k):
        # Let the disconnect watcher observe the closed client.
        await asyncio.sleep(0.01)
        return "state"

    monkeypatch.setattr(endpoints, "run_workflow", _run)
    response = await endpoints.generate_project(
        _generate_request(), {"sub": "42"}, _Request(disconnected=True), object()
    )
    assert response.success is True


@pytest.mark.asyncio
async def test_generate_watcher_swallows_errors(monkeypatch):
    _patch_generate(monkeypatch)

    async def _run(*_a, **_k):
        await asyncio.sleep(0.01)
        return "state"

    monkeypatch.setattr(endpoints, "run_workflow", _run)
    response = await endpoints.generate_project(
        _generate_request(), {"sub": "42"},
        _Request(exc=RuntimeError("socket gone")), object(),
    )
    assert response.success is True


@pytest.mark.asyncio
async def test_generate_workflow_handler_and_watcher_loop(monkeypatch):
    agent = SimpleNamespace(
        generate=AsyncMock(return_value=dict(GENERATED))
    )
    monkeypatch.setattr(endpoints, "OrchestratorAgent", lambda **_: agent)

    captured = {}

    def _build(_name, _endpoint, handler):
        captured["handler"] = handler
        return SimpleNamespace(handler=handler)

    monkeypatch.setattr(endpoints, "build_legacy_workflow", _build)

    async def _run_workflow(workflow, **_kwargs):
        # Exercise the legacy handler and the empty progress callback.
        await workflow.handler(None)
        await asyncio.sleep(0)
        return "state"

    monkeypatch.setattr(endpoints, "run_workflow", _run_workflow)
    monkeypatch.setattr(endpoints, "get_legacy_result", lambda state: dict(GENERATED))

    class _Flapping:
        def __init__(self):
            self.calls = 0

        async def is_disconnected(self):
            self.calls += 1
            return self.calls > 1

    real_sleep = asyncio.sleep

    async def _fast_sleep(delay, *a, **k):
        if delay == 1.0:
            return None
        return await real_sleep(delay)

    monkeypatch.setattr(endpoints.asyncio, "sleep", _fast_sleep)
    response = await endpoints.generate_project(
        _generate_request(), {"sub": "42"}, _Flapping(), object()
    )
    assert response.success is True
    agent.generate.assert_awaited_once()


@pytest.mark.asyncio
async def test_generate_validation_failure_returns_400(monkeypatch):
    failing = dict(GENERATED, validation={"runnable": False})
    _patch_generate(monkeypatch, result=failing)
    with pytest.raises(HTTPException) as error:
        await endpoints.generate_project(
            _generate_request(), {"sub": "42"}, _Request(), object()
        )
    assert error.value.status_code == 400


@pytest.mark.asyncio
async def test_generate_runtime_validation_pending_still_succeeds(monkeypatch):
    pending = dict(
        GENERATED,
        success=False,
        validation={"runnable": True, "is_valid": True, "status": "partial"},
    )
    _patch_generate(monkeypatch, result=pending)

    response = await endpoints.generate_project(
        _generate_request(), {"sub": "42"}, _Request(), object()
    )

    assert response.success is True
    assert response.validation["status"] == "partial"


@pytest.mark.asyncio
async def test_generate_unexpected_failure_returns_500(monkeypatch):
    _patch_generate(monkeypatch)
    monkeypatch.setattr(
        endpoints, "run_workflow", AsyncMock(side_effect=RuntimeError("boom"))
    )
    with pytest.raises(HTTPException) as error:
        await endpoints.generate_project(
            _generate_request(), {"sub": "42"}, _Request(), object()
        )
    assert error.value.status_code == 500


@pytest.mark.asyncio
async def test_generate_timeout_returns_504(monkeypatch):
    _patch_generate(monkeypatch)
    monkeypatch.setattr(
        endpoints.asyncio,
        "wait_for",
        AsyncMock(side_effect=asyncio.TimeoutError),
    )
    db = _db(_result(None), _result(None))

    with pytest.raises(HTTPException) as error:
        await endpoints.generate_project(
            _generate_request(), {"sub": "42"}, _Request(), db
        )

    assert error.value.status_code == 504
    assert "超时" in error.value.detail["message"]
    assert db.commit.await_count >= 2


@pytest.mark.asyncio
async def test_generate_timeout_is_capped_below_gateway_deadline(monkeypatch):
    _patch_generate(monkeypatch)
    captured = {}

    async def _wait_for(awaitable, timeout):
        captured["timeout"] = timeout
        await awaitable
        return "state"

    monkeypatch.setattr(endpoints.asyncio, "wait_for", _wait_for)

    response = await endpoints.generate_project(
        _generate_request(timeout_seconds=1800), {"sub": "42"}, _Request(), object()
    )

    assert response.success is True
    assert captured["timeout"] == endpoints.SYNC_GENERATE_DEADLINE_SECONDS
    assert captured["timeout"] < 300


@pytest.mark.asyncio
async def test_generate_provider_config_failure_returns_503(monkeypatch):
    _patch_generate(monkeypatch)

    def _missing_provider(**_kwargs):
        raise RuntimeError("Provider siliconflow is not configured")

    monkeypatch.setattr(endpoints, "OrchestratorAgent", _missing_provider)
    db = _db(_result(None), _result(None))

    with pytest.raises(HTTPException) as error:
        await endpoints.generate_project(
            _generate_request(), {"sub": "42"}, _Request(), db
        )

    assert error.value.status_code == 503
    assert "API Key" in error.value.detail["message"]
    assert db.commit.await_count >= 2


@pytest.mark.asyncio
async def test_download_success_and_failure(monkeypatch, tmp_path):
    project = tmp_path / "proj"
    project.mkdir()
    monkeypatch.setattr(endpoints, "_validate_project_path", lambda path, user: project)
    monkeypatch.setattr(endpoints, "tempfile", SimpleNamespace(mkdtemp=lambda: str(tmp_path)))

    def _zip_ok(source, target):
        target.write_bytes(b"zip")
        return True

    monkeypatch.setattr(endpoints, "_create_zip_archive_safe", _zip_ok)
    response = await endpoints.download_project("1/proj", {"sub": "1"})
    assert response.filename == "proj.zip"

    def _zip_fail(source, target):
        return False

    monkeypatch.setattr(endpoints, "_create_zip_archive_safe", _zip_fail)
    with pytest.raises(HTTPException) as error:
        await endpoints.download_project("1/proj", {"sub": "1"})
    assert error.value.status_code == 500


@pytest.mark.asyncio
async def test_get_project_files_sorts_priority(tmp_path, monkeypatch):
    project = tmp_path / "proj"
    project.mkdir()
    monkeypatch.setattr(endpoints, "_validate_project_path", lambda path, user: project)

    async def _files(_dir):
        for path in ("zeta.py", "README.md", "package.json"):
            yield {"path": path, "name": path}

    monkeypatch.setattr(endpoints, "_collect_files", _files)
    result = await endpoints.get_project_files("1/proj", {"sub": "1"})
    assert [f["path"] for f in result["files"]] == [
        "README.md", "package.json", "zeta.py",
    ]
    assert result["total"] == 3


@pytest.mark.asyncio
async def test_read_project_file_paths(tmp_path, monkeypatch):
    project = tmp_path / "proj"
    project.mkdir()
    (project / "a.py").write_text("print(1)", encoding="utf-8")
    (project / "bin.dat").write_bytes(b"\xff\xfe\x00")
    (project / "sub").mkdir()
    monkeypatch.setattr(endpoints, "_validate_project_path", lambda path, user: project)

    ok = await endpoints.read_project_file("1/proj", "a.py", {"sub": "1"})
    assert ok["mime_type"] == "text/x-python"

    binary = await endpoints.read_project_file("1/proj", "bin.dat", {"sub": "1"})
    assert binary["content"] == "[二进制文件，无法显示]"

    with pytest.raises(HTTPException) as error:
        await endpoints.read_project_file("1/proj", "../escape.py", {"sub": "1"})
    assert error.value.status_code == 403

    with pytest.raises(HTTPException) as error:
        await endpoints.read_project_file("1/proj", "missing.py", {"sub": "1"})
    assert error.value.status_code == 404

    with pytest.raises(HTTPException) as error:
        await endpoints.read_project_file("1/proj", "sub", {"sub": "1"})
    assert error.value.status_code == 400


@pytest.mark.asyncio
async def test_read_project_file_read_error(tmp_path, monkeypatch):
    project = tmp_path / "proj"
    project.mkdir()
    target = project / "a.py"
    target.write_text("x", encoding="utf-8")
    monkeypatch.setattr(endpoints, "_validate_project_path", lambda path, user: project)

    from pathlib import Path

    original = Path.read_text

    def _explode(self, *a, **k):
        if self == target.resolve() or self == target:
            raise OSError("read failed")
        return original(self, *a, **k)

    monkeypatch.setattr(Path, "read_text", _explode)
    with pytest.raises(HTTPException) as error:
        await endpoints.read_project_file("1/proj", "a.py", {"sub": "1"})
    assert error.value.status_code == 500


@pytest.mark.asyncio
async def test_delete_project_file_paths(tmp_path, monkeypatch):
    project = tmp_path / "proj"
    project.mkdir()
    (project / "a.py").write_text("x", encoding="utf-8")
    (project / "sub").mkdir()
    monkeypatch.setattr(endpoints, "_validate_project_path", lambda path, user: project)

    result = await endpoints.delete_project_file("1/proj", "a.py", {"sub": "1"})
    assert result["status"] == "deleted"
    assert not (project / "a.py").exists()

    with pytest.raises(HTTPException) as error:
        await endpoints.delete_project_file("1/proj", "../x", {"sub": "1"})
    assert error.value.status_code == 403

    with pytest.raises(HTTPException) as error:
        await endpoints.delete_project_file("1/proj", "missing.py", {"sub": "1"})
    assert error.value.status_code == 404

    with pytest.raises(HTTPException) as error:
        await endpoints.delete_project_file("1/proj", "sub", {"sub": "1"})
    assert error.value.status_code == 400


@pytest.mark.asyncio
async def test_delete_project_file_unlink_failure(tmp_path, monkeypatch):
    project = tmp_path / "proj"
    project.mkdir()
    target = project / "a.py"
    target.write_text("x", encoding="utf-8")
    monkeypatch.setattr(endpoints, "_validate_project_path", lambda path, user: project)

    from pathlib import Path

    def _explode(self, *a, **k):
        raise OSError("denied")

    monkeypatch.setattr(Path, "unlink", _explode)
    with pytest.raises(HTTPException) as error:
        await endpoints.delete_project_file("1/proj", "a.py", {"sub": "1"})
    assert error.value.status_code == 500


@pytest.mark.asyncio
async def test_import_files_guards_and_success(monkeypatch):
    with pytest.raises(HTTPException) as error:
        await endpoints.import_project_files(
            SimpleNamespace(files=[], project_name=None), {"sub": ""}
        )
    assert error.value.status_code == 401

    request = SimpleNamespace(
        files=[SimpleNamespace(path="a.py", content="x")], project_name="demo"
    )
    monkeypatch.setattr(
        endpoints, "materialize_imported_project",
        lambda user, files, project_name=None: {"project_path": "1/demo", "files": ["a.py"]},
    )
    assert await endpoints.import_project_files(request, {"sub": "1"}) == {
        "project_path": "1/demo", "files": ["a.py"],
    }

    def _bad(*_a, **_k):
        raise ValueError("too many")

    monkeypatch.setattr(endpoints, "materialize_imported_project", _bad)
    with pytest.raises(HTTPException) as error:
        await endpoints.import_project_files(request, {"sub": "1"})
    assert error.value.status_code == 400


@pytest.mark.asyncio
async def test_save_project_guards_and_success(monkeypatch):
    monkeypatch.setattr(endpoints, "MAX_SAVED_PROJECTS_PER_USER", 2)
    with pytest.raises(HTTPException) as error:
        await endpoints.save_project(
            SimpleNamespace(project_data="{}", name="n"), {"sub": ""}, _db()
        )
    assert error.value.status_code == 401

    with pytest.raises(HTTPException) as error:
        await endpoints.save_project(
            SimpleNamespace(project_data="not json", name="n"), {"sub": "1"}, _db()
        )
    assert error.value.status_code == 400

    with pytest.raises(HTTPException) as error:
        await endpoints.save_project(
            SimpleNamespace(project_data="{}", name="n"), {"sub": "1"},
            _db(_result(2)),
        )
    assert error.value.status_code == 400

    db = _db(_result(0))

    async def _refresh(obj):
        obj.id = 7
        obj.created_at = datetime.now(timezone.utc)

    db.refresh = AsyncMock(side_effect=_refresh)
    response = await endpoints.save_project(
        SimpleNamespace(
            project_data="{}", name="n", description="d", project_path="1/p",
        ),
        {"sub": "1"}, db,
    )
    assert response.id == 7
    assert db.add.call_args.args[0].updated_at is not None


@pytest.mark.asyncio
async def test_save_project_unexpected_error():
    async def _boom(*_a, **_k):
        raise RuntimeError("db down")

    db = SimpleNamespace(
        execute=_boom, add=MagicMock(), commit=AsyncMock(), refresh=AsyncMock(),
    )
    with pytest.raises(HTTPException) as error:
        await endpoints.save_project(
            SimpleNamespace(project_data="{}", name="n"), {"sub": "1"}, db
        )
    assert error.value.status_code == 500


@pytest.mark.asyncio
async def test_record_generate_session_creates_and_updates():
    db = _db(_result(None))
    await endpoints._record_generate_session(
        db,
        user_id="1",
        session_id="s1",
        requirement="r",
        output_dir="/tmp/p",
        status="completed",
        files_generated=3,
        files_total=3,
    )
    saved = db.add.call_args.args[0]
    assert saved.status == "completed"
    assert saved.lifecycle_status == "terminal"
    assert saved.files_generated == 3
    assert saved.files_total == 3
    assert saved.completed_at is not None

    existing = endpoints.ProjectSession(
        session_id="s1", user_id="1", requirement="old",
        output_dir="old", status="failed",
    )
    await endpoints._record_generate_session(
        _db(_result(existing)),
        user_id="1",
        session_id="s1",
        requirement="new",
        output_dir="/tmp/new",
        status="completed",
        files_generated=1,
        files_total=1,
    )
    assert existing.requirement == "new"
    assert existing.output_dir == "/tmp/new"
    assert existing.lifecycle_status == "terminal"
    assert existing.files_generated == 1
    assert existing.files_total == 1
    assert existing.error_message is None


@pytest.mark.asyncio
async def test_record_generate_session_running_reopens_terminal_row():
    existing = endpoints.ProjectSession(
        session_id="s1",
        user_id="1",
        requirement="old",
        output_dir="old",
        status="failed",
        lifecycle_status="terminal",
        completed_at=datetime.now(timezone.utc),
    )

    await endpoints._record_generate_session(
        _db(_result(existing)),
        user_id="1",
        session_id="s1",
        requirement="new",
        output_dir="/tmp/new",
        status="running",
    )

    assert existing.status == "running"
    assert existing.lifecycle_status == "active"
    assert existing.completed_at is None


@pytest.mark.asyncio
async def test_list_saved_projects_guards_and_success():
    with pytest.raises(HTTPException) as error:
        await endpoints.list_saved_projects({"sub": None}, _db(), 0, 50)
    assert error.value.status_code == 401

    created = datetime.now(timezone.utc)
    row = SimpleNamespace(
        id=1, name="n", description=None, project_path=None,
        created_at=created, updated_at=None,
    )
    list_result = MagicMock()
    list_result.scalars.return_value.all.return_value = [row]
    result = await endpoints.list_saved_projects(
        {"sub": "1"}, _db(_result(1), list_result), 0, 50
    )
    assert result.total == 1
    assert result.projects[0]["id"] == 1
    assert result.projects[0]["updated_at"] == created.isoformat()

    async def _boom(*_a, **_k):
        raise RuntimeError("db down")

    with pytest.raises(HTTPException) as error:
        await endpoints.list_saved_projects(
            {"sub": "1"}, SimpleNamespace(execute=_boom), 0, 50
        )
    assert error.value.status_code == 500


@pytest.mark.asyncio
async def test_saved_project_round_trip_uses_real_db(test_db, test_user):
    await endpoints.save_project(
        SimpleNamespace(
            project_data='{"requirement": "demo", "sessionId": "s1"}',
            name="demo",
            description="round trip",
            project_path=None,
        ),
        {"sub": "1"},
        test_db,
    )

    listed = await endpoints.list_saved_projects({"sub": "1"}, test_db, 0, 50)

    assert listed.total == 1
    assert listed.projects[0]["name"] == "demo"
    assert listed.projects[0]["updated_at"] is not None


@pytest.mark.asyncio
async def test_load_saved_project_guards_and_paths():
    with pytest.raises(HTTPException) as error:
        await endpoints.load_saved_project(1, {"sub": None}, _db())
    assert error.value.status_code == 401

    with pytest.raises(HTTPException) as error:
        await endpoints.load_saved_project(1, {"sub": "1"}, _db(_result(None)))
    assert error.value.status_code == 404

    project = SimpleNamespace(
        id=1, name="n", description=None, project_path=None,
        project_data="{}", created_at=datetime.now(timezone.utc), updated_at=None,
    )
    loaded = await endpoints.load_saved_project(1, {"sub": "1"}, _db(_result(project)))
    assert loaded.id == 1

    async def _boom(*_a, **_k):
        raise RuntimeError("db down")

    with pytest.raises(HTTPException) as error:
        await endpoints.load_saved_project(
            1, {"sub": "1"}, SimpleNamespace(execute=_boom)
        )
    assert error.value.status_code == 500


@pytest.mark.asyncio
async def test_delete_saved_project_guards_and_paths():
    with pytest.raises(HTTPException) as error:
        await endpoints.delete_saved_project(1, {"sub": None}, _db())
    assert error.value.status_code == 401

    with pytest.raises(HTTPException) as error:
        await endpoints.delete_saved_project(1, {"sub": "1"}, _db(_result(None, rowcount=0)))
    assert error.value.status_code == 404

    deleted = await endpoints.delete_saved_project(
        1, {"sub": "1"}, _db(_result(None, rowcount=1))
    )
    assert deleted == {"status": "deleted", "project_id": 1}

    async def _boom(*_a, **_k):
        raise RuntimeError("db down")

    with pytest.raises(HTTPException) as error:
        await endpoints.delete_saved_project(
            1, {"sub": "1"}, SimpleNamespace(execute=_boom, commit=AsyncMock())
        )
    assert error.value.status_code == 500


def test_build_agent_config_forwards_user_key_credentials():
    from app.api.v1.ai_agent.helpers import _build_agent_config

    request = GenerateRequest(
        requirement="build",
        session_id="session-1",
        api_key_token="user-token",
        provider_id="provider-1",
    )

    config = _build_agent_config(request)

    assert config.api_key_token == "user-token"
    assert config.provider_id == "provider-1"


@pytest.mark.asyncio
async def test_agent_call_llm_forwards_user_key_credentials(monkeypatch):
    from app.utils import agent_core

    captured = {}

    async def fake_call_llm(**kwargs):
        captured.update(kwargs)
        return {"choices": []}

    class _Adapter:
        def __init__(self, _model):
            pass

        def get_config(self, _key, default):
            return default

    monkeypatch.setattr(agent_core, "ModelAdapter", _Adapter)
    monkeypatch.setattr(agent_core, "call_llm", fake_call_llm)
    agent = agent_core.ProjectGeneratorAgent(
        config=AgentConfig(
            model="Qwen/Qwen2.5-7B-Instruct",
            api_key_token="user-token",
            provider_id="provider-1",
        )
    )

    await agent._call_llm([{"role": "user", "content": "hello"}])

    assert captured["api_key_token"] == "user-token"
    assert captured["provider_id"] == "provider-1"
