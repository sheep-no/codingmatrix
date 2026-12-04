"""Rejected origins must not receive any CORS capabilities."""

from fastapi import FastAPI
from fastapi.testclient import TestClient

from app.middleware.cors import StrictCORSMiddleware


def _client() -> TestClient:
    app = FastAPI()
    app.add_middleware(
        StrictCORSMiddleware,
        allow_origins=["https://good.example"],
        allow_credentials=True,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    @app.get("/ping")
    async def ping():
        return {"ok": True}

    return TestClient(app)


def _cors_header_names(response) -> set[str]:
    return {name.lower() for name in response.headers if name.lower().startswith("access-control-")}


def test_allowed_origin_preflight_keeps_cors_headers():
    response = _client().options(
        "/ping",
        headers={
            "Origin": "https://good.example",
            "Access-Control-Request-Method": "GET",
        },
    )

    assert response.status_code == 200
    assert response.headers["access-control-allow-origin"] == "https://good.example"
    assert response.headers["access-control-allow-credentials"] == "true"


def test_rejected_origin_preflight_has_no_cors_headers():
    response = _client().options(
        "/ping",
        headers={
            "Origin": "https://evil.example",
            "Access-Control-Request-Method": "GET",
            "Access-Control-Request-Headers": "authorization",
        },
    )

    assert response.status_code == 400
    assert _cors_header_names(response) == set()


def test_rejected_origin_get_has_no_cors_headers():
    response = _client().get("/ping", headers={"Origin": "https://evil.example"})

    assert response.status_code == 200
    assert _cors_header_names(response) == set()


def test_allowed_origin_get_mirrors_origin():
    response = _client().get("/ping", headers={"Origin": "https://good.example"})

    assert response.status_code == 200
    assert response.headers["access-control-allow-origin"] == "https://good.example"
    assert response.headers["access-control-allow-credentials"] == "true"
