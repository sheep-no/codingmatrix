"""第十批反馈回归：模型探测、未知模型、检索区分度、相似度阈值、HEAD。"""

from types import SimpleNamespace

import pytest
from fastapi import HTTPException
from starlette.requests import Request

import app.api.v1.aicloud as aicloud
import app.api.v1.apikey as apikey
import app.services.provider_health as provider_health
from app.api.v1.ai_agent import orchestrate_endpoints
from app.middleware.head_support import HeadSupportMiddleware
from app.utils.aicloud.knowledge_processor import search_similar_chunks


def _request() -> Request:
    return Request({"type": "http", "method": "POST", "path": "/", "headers": []})


class _FakeResponse:
    def __init__(self, status_code=200, payload=None):
        self.status_code = status_code
        self._payload = payload

    def json(self):
        if isinstance(self._payload, Exception):
            raise self._payload
        return self._payload


class _FakeClient:
    response = _FakeResponse()

    def __init__(self, *args, **kwargs):
        pass

    async def __aenter__(self):
        return self

    async def __aexit__(self, exc_type, exc, tb):
        return False

    async def get(self, url, headers=None):
        return self.response


@pytest.mark.asyncio
async def test_fetch_models_deduplicates_ids(monkeypatch):
    _FakeClient.response = _FakeResponse(
        payload={
            "data": [
                {"id": "a"},
                {"id": "a"},
                {"name": "b"},
                "c",
                {"missing": "id"},
            ]
        }
    )
    monkeypatch.setattr(provider_health.httpx, "AsyncClient", _FakeClient)

    models = await provider_health.ProviderHealthChecker().fetch_models("openai", "k")

    assert models == ["a", "b", "c"]


@pytest.mark.asyncio
async def test_fetch_models_returns_empty_on_bad_payload(monkeypatch):
    _FakeClient.response = _FakeResponse(payload=ValueError("bad json"))
    monkeypatch.setattr(provider_health.httpx, "AsyncClient", _FakeClient)

    models = await provider_health.ProviderHealthChecker().fetch_models("openai", "k")

    assert models == []


@pytest.mark.asyncio
async def test_test_key_reports_models_and_empty_model_message(monkeypatch):
    class _Manager:
        def get_key(self, user_id, token):
            return "k"

        def get_metadata(self, user_id, token):
            return SimpleNamespace(provider="openai")

        def update_status(self, user_id, token, status):
            pass

    class _Checker:
        def __init__(self, models):
            self.models = models

        async def check_detailed(self, provider, key):
            return True, "连接成功", True

        async def fetch_models(self, provider, key):
            return self.models

    monkeypatch.setattr(apikey, "get_apikey_manager", lambda: _Manager())

    monkeypatch.setattr(apikey, "get_health_checker", lambda: _Checker(["m1"]))
    response = await apikey.test_key(
        _request(), apikey.TestKeyRequest(token="t"), "u"
    )
    assert response.models == ["m1"]
    assert response.message == "连接成功"

    monkeypatch.setattr(apikey, "get_health_checker", lambda: _Checker([]))
    response = await apikey.test_key(
        _request(), apikey.TestKeyRequest(token="t"), "u"
    )
    assert response.models == []
    assert response.message == "已连通但未获取到模型列表"


def test_unknown_chat_model_returns_400(monkeypatch):
    monkeypatch.setattr(aicloud, "get_model", lambda model_id: None)
    monkeypatch.setattr(
        aicloud,
        "get_available_models",
        lambda: [SimpleNamespace(id="qwen3-8b")],
    )

    with pytest.raises(HTTPException) as exc:
        aicloud._resolve_chat_model("deepseek-ai/DeepSeek-V3")

    assert exc.value.status_code == 400
    assert "未知模型 id" in exc.value.detail
    assert "qwen3-8b" in exc.value.detail


def test_relevance_scores_are_differentiated_by_query(monkeypatch):
    sessions = [
        SimpleNamespace(session_id=f"s{i}", requirement=text)
        for i, text in enumerate(
            ["登录模块修复", "支付模块改造", "登录页面样式调整", "导出报表"]
        )
    ]
    scores = {session.session_id: 0.8 for session in sessions}

    diversified = orchestrate_endpoints._diversify_relevance_scores(
        "修复登录 bug", sessions, scores
    )

    assert diversified["s0"] > diversified["s1"]
    assert diversified["s2"] > diversified["s3"]
    assert len({round(value, 4) for value in diversified.values()}) > 1


def test_lexical_score_map_orders_matching_sessions_first():
    sessions = [
        SimpleNamespace(session_id="login", requirement="修复登录模块"),
        SimpleNamespace(session_id="report", requirement="导出报表"),
    ]

    scores = orchestrate_endpoints._lexical_score_map("登录", sessions)

    assert scores["login"] > scores["report"]


def test_diversify_keeps_zero_scores_without_key_error():
    sessions = [
        SimpleNamespace(session_id=f"s{i}", requirement=text)
        for i, text in enumerate(["登录修复", "支付改造", "登录样式", "报表"])
    ]
    scores = {"s0": 0.8, "s1": 0.8, "s2": 0.8, "s3": 0.0}

    diversified = orchestrate_endpoints._diversify_relevance_scores(
        "登录", sessions, scores
    )

    assert diversified["s3"] == 0.0
    assert diversified["s0"] != diversified["s1"]


def test_search_similar_chunks_filters_below_threshold():
    chunks = [(SimpleNamespace(), [1.0, 0.0]), (SimpleNamespace(), [0.5, 0.5])]

    results = search_similar_chunks([1.0, 0.0], chunks, top_k=5, min_score=0.9)

    assert len(results) == 1
    assert results[0][1] == pytest.approx(1.0)


@pytest.mark.asyncio
async def test_head_requests_are_replayed_as_get_without_body():
    seen = {}

    async def asgi_app(scope, receive, send):
        seen["method"] = scope["method"]
        await send({"type": "http.response.start", "status": 200, "headers": []})
        await send({"type": "http.response.body", "body": b"payload"})

    sent = []
    scope = {"type": "http", "path": "/", "method": "HEAD", "headers": []}

    async def receive():
        return {"type": "http.request", "body": b"", "more_body": False}

    async def send(message):
        sent.append(message)

    await HeadSupportMiddleware(asgi_app)(scope, receive, send)

    assert seen["method"] == "GET"
    assert sent[1]["body"] == b""
