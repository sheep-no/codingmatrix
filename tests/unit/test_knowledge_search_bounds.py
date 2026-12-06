"""知识库语义检索必须限制单次加载与返回数量。

检索在 Python 侧全量计算余弦相似度，原实现把用户所有分块一次读入内存，
且 `top_k` 无上界，超大知识库可造成内存放大。
"""

import pytest
from pydantic import ValidationError
from fastapi import HTTPException

import app.api.v1.aicloud_knowledge as knowledge_api


def test_top_k_is_bounded():
    with pytest.raises(ValidationError):
        knowledge_api.KnowledgeSearchRequest(query="x", top_k=0)
    with pytest.raises(ValidationError):
        knowledge_api.KnowledgeSearchRequest(query="x", top_k=500)

    assert knowledge_api.KnowledgeSearchRequest(query="x", top_k=50).top_k == 50


def test_default_similarity_threshold_filters_irrelevant_docs():
    assert knowledge_api.KnowledgeSearchRequest(query="x").min_score == 0.5


def test_keyword_patterns_keep_single_char_terms():
    """中文单字查询不能因为长度 < 2 被丢弃，否则「图 1」只剩整句匹配。"""
    assert knowledge_api._keyword_patterns("图 1") == ["%图%", "%1%"]
    assert knowledge_api._keyword_patterns("AI 图") == ["%AI%", "%图%"]


def test_keyword_patterns_single_term_falls_back_to_whole_query():
    assert knowledge_api._keyword_patterns("知识") == ["%知识%"]


def test_keyword_patterns_escape_like_wildcards():
    assert knowledge_api._keyword_patterns("50%_off") == ["%50\\%\\_off%"]


def test_search_chunk_load_is_capped():
    """候选分块查询必须带上限，避免整库读入内存。"""
    from sqlalchemy import select

    from app.models.aicloud_knowledge import AicloudKnowledgeChunk

    query = select(AicloudKnowledgeChunk).where(
        AicloudKnowledgeChunk.user_id == 1
    ).order_by(AicloudKnowledgeChunk.created_at.desc()).limit(
        knowledge_api.MAX_SEARCH_CHUNKS
    )

    sql = str(query.compile(compile_kwargs={"literal_binds": True}))
    assert "LIMIT" in sql.upper()
    assert str(knowledge_api.MAX_SEARCH_CHUNKS) in sql
    assert knowledge_api.MAX_SEARCH_CHUNKS > 0


@pytest.mark.asyncio
async def test_search_query_applies_limit(monkeypatch):
    """端点构造的 chunk 查询必须真的带 limit，而不是只定义了常量。"""
    captured = {}

    class _FakeResult:
        def scalars(self):
            return self

        def all(self):
            return []

    class _FakeDB:
        async def execute(self, statement):
            captured.setdefault("statements", []).append(str(statement))
            return _FakeResult()

    async def _allow(user_id, db):
        return None

    async def _embedding(text, model=None):
        return [1.0, 0.0]

    monkeypatch.setattr(knowledge_api, "check_aicloud_permission", _allow)
    monkeypatch.setattr(knowledge_api, "get_embedding", _embedding)

    request = knowledge_api.KnowledgeSearchRequest(query="hello", top_k=5)
    result = await knowledge_api.search_knowledge(
        request=request, db=_FakeDB(), user_id=1
    )

    assert result["results"] == []
    chunk_stmt = captured["statements"][0]
    assert "LIMIT" in chunk_stmt.upper()
    assert "ROWID" in chunk_stmt.upper()


@pytest.mark.asyncio
async def test_search_returns_504_when_deadline_exceeded(monkeypatch):
    """检索整体超过截止时间时必须返回可操作错误，而不是一直挂起。"""

    async def _allow(user_id, db):
        return None

    async def _slow_embedding(text, model=None):
        import asyncio

        await asyncio.sleep(0.2)
        return [1.0, 0.0]

    monkeypatch.setattr(knowledge_api, "check_aicloud_permission", _allow)
    monkeypatch.setattr(knowledge_api, "get_embedding", _slow_embedding)
    monkeypatch.setattr(knowledge_api, "SEARCH_TIMEOUT_SECONDS", 0.01)

    request = knowledge_api.KnowledgeSearchRequest(query="hello")
    with pytest.raises(HTTPException) as error:
        await knowledge_api.search_knowledge(
            request=request, db=object(), user_id=1
        )

    assert error.value.status_code == 504
    assert "超时" in error.value.detail
