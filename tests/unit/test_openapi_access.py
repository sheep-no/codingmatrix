"""The API schema is an internal artifact and must require admin access."""

from fastapi.testclient import TestClient

from app.main import app
from app.utils.security import verify_token


def _client() -> TestClient:
    return TestClient(app)


def _override(level: str) -> None:
    app.dependency_overrides[verify_token] = lambda: {
        "sub": "1",
        "permission_level": level,
    }


def teardown_function() -> None:
    app.dependency_overrides.pop(verify_token, None)


def test_openapi_requires_authentication():
    response = _client().get("/api/openapi.json")

    assert response.status_code == 401


def test_openapi_rejects_non_admin_user():
    _override("normal")

    response = _client().get("/api/openapi.json")

    assert response.status_code == 403


def test_openapi_returns_schema_for_admin():
    _override("admin")

    response = _client().get("/api/openapi.json")

    assert response.status_code == 200
    assert "/api/v1/health" in response.json()["paths"]
