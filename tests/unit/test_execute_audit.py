"""Sandbox static-rejection reasons should be written to the audit log."""

import pytest

from app.api.v1 import aicloud
from app.schema.aicloud import CodeExecuteRequest
from app.utils.aicloud.code_executor import CodeExecutionResult


@pytest.mark.asyncio
async def test_static_rejection_reason_is_audited(monkeypatch, tmp_path):
    captured = {}

    async def noop_permission(user_id, db):
        return None

    async def capture_log(**kwargs):
        captured.update(kwargs)

    class FakeExecutor:
        def __init__(self, workspace_path):
            self.workspace_path = workspace_path

        async def execute(self, code, language, timeout):
            return CodeExecutionResult(
                success=False,
                output="",
                error="禁止导入模块: os",
                exit_code=1,
                execution_time=0.0,
                language="python",
            )

    monkeypatch.setattr(aicloud, "check_aicloud_permission", noop_permission)
    monkeypatch.setattr(aicloud, "log_operation", capture_log)
    monkeypatch.setattr(
        "app.utils.aicloud.code_executor.CodeExecutor", FakeExecutor
    )
    monkeypatch.setattr(
        "app.utils.aicloud.sandbox.get_sandbox_workspace_path",
        lambda user_id: str(tmp_path),
    )

    await aicloud.execute_code(
        CodeExecuteRequest(code="import os", language="python"),
        db=object(),
        user_id=1,
    )

    assert captured["operation"] == "code_execute"
    assert captured["status"] == "error"
    assert captured["details"]["error"] == "禁止导入模块: os"
    assert captured["details"]["static_rejection"] is True
