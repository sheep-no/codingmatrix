"""
AI Cloud 知识库 API 端点

包含：
- POST /api/v1/aicloud/knowledge/upload - 上传文档
- GET /api/v1/aicloud/knowledge/docs - 获取文档列表
- DELETE /api/v1/aicloud/knowledge/docs/{doc_id} - 删除文档
- POST /api/v1/aicloud/knowledge/search - 检索知识库
"""

import asyncio
import logging
import os
import re
import uuid
from pathlib import Path
from typing import Optional

from fastapi import APIRouter, Depends, File, Form, HTTPException, UploadFile, status
from pydantic import BaseModel, Field
from sqlalchemy import delete, or_, select, text
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import BASE_DIR
from app.core.file_validator import sanitize_display_filename
from app.db.database import get_db
from app.models.aicloud_knowledge import AicloudKnowledgeChunk, AicloudKnowledgeDoc
from app.utils.aicloud.knowledge_processor import (
    DEFAULT_EMBEDDING_MODEL,
    chunk_text,
    embed_chunks_with_error,
    parse_document,
    search_similar_chunks,
)
from app.utils.aicloud.permission import check_aicloud_permission
from app.utils.AiCodeUtil import get_embedding
from app.utils.security import verify_token

logger = logging.getLogger(__name__)
router = APIRouter(prefix="/aicloud/knowledge", tags=["aicloud-knowledge"])


class KnowledgeSearchRequest(BaseModel):
    """知识库搜索请求"""
    query: str
    collection: Optional[str] = "default"
    top_k: int = Field(default=5, ge=1, le=50)
    min_score: float = Field(default=0.5, ge=0.0, le=1.0, description="最低相似度阈值")

# 知识库存储路径，基于项目根目录解析，避免依赖外部固定路径
KNOWLEDGE_STORAGE_PATH = str(BASE_DIR / "data" / "knowledge")

# 单文档上传上限，避免超大文件读入内存并阻塞解析
MAX_DOCUMENT_SIZE = 20 * 1024 * 1024

# 语义检索需要在 Python 侧逐块算相似度。每块 embedding 以 JSON 保存，空间占用
# 远大于文本，整库读取会把 8892 个片段的 113MB 数据全部拉入内存。这里只取最近
# 写入的一批片段，优先保证检索在交互时间内返回。
MAX_SEARCH_CHUNKS = 1000

# 关键词预筛只读取 content 小字段，避免每次检索都从磁盘拉取上百 MB 的 embedding。
KEYWORD_CANDIDATE_LIMIT = 200

# 检索包含一次向量化与本地相似度计算，整体超过该时限就返回 504，避免请求挂死。
SEARCH_TIMEOUT_SECONDS = 20.0

# 未配置 Key 时 get_embedding 抛 401；与临时故障区分开，前端才能给出可操作提示。
_KEY_MISSING_HINTS = ("API Key 未配置", "未配置", "not configured")
_EMBEDDING_DISABLED_HINTS = ("已被禁用",)


def _embedding_key_missing(error: Optional[Exception]) -> bool:
    if error is None:
        return False
    if getattr(error, "status_code", None) == 401:
        return True
    detail = str(getattr(error, "detail", None) or error)
    return any(hint in detail for hint in _KEY_MISSING_HINTS)


def _embedding_model_disabled(error: Optional[Exception]) -> bool:
    """区分「嵌入模型被管理员禁用」与其他向量化故障。"""
    if error is None:
        return False
    detail = str(getattr(error, "detail", None) or error)
    return any(hint in detail for hint in _EMBEDDING_DISABLED_HINTS)


async def get_current_user_id(token: dict = Depends(verify_token)) -> int:
    """从 JWT token 获取当前用户 ID"""
    user_id_str = token.get("sub")
    if not user_id_str:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid token: missing user ID"
        )
    return int(user_id_str)


def _sanitize_upload_filename(filename: str | None) -> str:
    """只保留文件名本身，拒绝目录片段、空名和超长名称。"""
    try:
        return sanitize_display_filename(filename)
    except ValueError as error:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=str(error),
        ) from error


def _embedding_failure(error: Optional[Exception]) -> tuple[int, str]:
    key_missing = _embedding_key_missing(error)
    model_disabled = _embedding_model_disabled(error)
    if key_missing:
        return (
            status.HTTP_503_SERVICE_UNAVAILABLE,
            "文本向量化服务未配置：请先在「设置 → API Key 管理」中添加 SiliconFlow Key，"
            "或联系管理员配置系统默认 Key",
        )
    if model_disabled:
        return status.HTTP_503_SERVICE_UNAVAILABLE, str(
            getattr(error, "detail", None) or error
        )
    return status.HTTP_500_INTERNAL_SERVER_ERROR, "文档向量化失败，请稍后重试"


async def _index_document(
    db: AsyncSession,
    doc: AicloudKnowledgeDoc,
    collection: str,
) -> int:
    """解析、分块、向量化并写入文档，供上传和失败重试共用。"""
    text_content = await asyncio.to_thread(parse_document, doc.file_path)
    chunks = await asyncio.to_thread(
        chunk_text,
        text_content,
        chunk_size=doc.chunk_size or 500,
        chunk_overlap=doc.chunk_overlap or 50,
    )
    if not chunks:
        doc.status = "failed"
        doc.error_message = "文档内容为空或无法解析"
        doc.chunk_count = 0
        await db.commit()
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="文档内容为空或无法解析",
        )

    chunks_with_vectors, embed_error = await embed_chunks_with_error(chunks)
    if not chunks_with_vectors:
        code, message = _embedding_failure(embed_error)
        doc.status = "failed"
        doc.error_message = message
        doc.chunk_count = 0
        await db.commit()
        raise HTTPException(status_code=code, detail=message)

    # 重试可能留下上一次的残块，先清空再写入，避免检索到旧内容。
    await db.execute(
        delete(AicloudKnowledgeChunk).where(
            AicloudKnowledgeChunk.doc_id == doc.id,
            AicloudKnowledgeChunk.user_id == doc.user_id,
        )
    )
    for chunk, vector in chunks_with_vectors:
        chunk_record = AicloudKnowledgeChunk(
            id=str(uuid.uuid4()),
            doc_id=doc.id,
            user_id=doc.user_id,
            content=chunk.content,
            content_hash=chunk.content_hash,
            embedding=str(vector),
            embedding_model=DEFAULT_EMBEDDING_MODEL,
            chunk_index=chunk.chunk_index,
            collection=collection,
        )
        db.add(chunk_record)

    doc.status = "completed"
    doc.error_message = None
    doc.chunk_count = len(chunks_with_vectors)
    await db.commit()
    return len(chunks_with_vectors)


@router.post("/upload")
async def upload_document(
    file: UploadFile = File(...),
    collection: str = Form("default"),
    description: Optional[str] = Form(None),
    tags: Optional[str] = Form(None),
    chunk_size: int = Form(500),
    chunk_overlap: int = Form(50),
    db: AsyncSession = Depends(get_db),
    user_id: int = Depends(get_current_user_id),
):
    """
    上传文档到知识库
    
    自动执行：
    1. 保存文件
    2. 解析文档内容
    3. 文本分块
    4. 向量化
    5. 存储到数据库
    """
    await check_aicloud_permission(user_id, db)

    safe_filename = _sanitize_upload_filename(file.filename)

    # 分块参数非法会让分块器原地打转，必须在写入任何文件前拦下
    if chunk_size <= 0 or chunk_overlap < 0 or chunk_overlap >= chunk_size:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="分块参数无效：chunk_size 需大于 0，chunk_overlap 需大于等于 0 且小于 chunk_size",
        )
    
    # 验证文件类型
    allowed_extensions = {".txt", ".md", ".pdf", ".docx", ".py", ".js", ".ts", ".json", ".yaml", ".yml", ".csv", ".log"}
    file_ext = Path(safe_filename).suffix.lower()
    if file_ext not in allowed_extensions:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=f"不支持的文件类型: {file_ext}"
        )
    
    # 生成文档 ID
    doc_id = str(uuid.uuid4())
    os.makedirs(KNOWLEDGE_STORAGE_PATH, exist_ok=True)
    file_path = os.path.join(KNOWLEDGE_STORAGE_PATH, f"{user_id}_{doc_id}{file_ext}")
    
    # 保存文件
    try:
        file_size = 0
        with open(file_path, "wb") as f:
            while chunk := await file.read(1024 * 1024):
                file_size += len(chunk)
                if file_size > MAX_DOCUMENT_SIZE:
                    raise HTTPException(
                        status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                        detail=f"文件过大，最大支持 {MAX_DOCUMENT_SIZE // 1024 // 1024}MB",
                    )
                f.write(chunk)
    except HTTPException:
        if os.path.exists(file_path):
            os.remove(file_path)
        raise
    except Exception as e:
        logger.error(f"文件保存失败: {e}")
        if os.path.exists(file_path):
            os.remove(file_path)
        raise HTTPException(status_code=500, detail="文件保存失败")
    
    # 创建文档记录
    doc = AicloudKnowledgeDoc(
        id=doc_id,
        user_id=user_id,
        filename=safe_filename,
        file_type=file_ext,
        file_size=file_size,
        file_path=file_path,
        status="processing",
        chunk_size=chunk_size,
        chunk_overlap=chunk_overlap,
        description=description,
        tags=tags,
    )
    db.add(doc)
    await db.commit()
    
    # 处理文档（解析、分块、向量化）
    try:
        chunk_count = await _index_document(db, doc, collection)
        return {
            "status": "success",
            "doc_id": doc_id,
            "filename": safe_filename,
            "chunk_count": chunk_count,
            "message": f"文档上传成功，已存储 {chunk_count} 个文本块"
        }
        
    except HTTPException:
        raise
    except Exception as e:
        logger.exception(f"文档处理失败: {doc_id}")
        # 解析/向量化异常可能已让事务进入失败状态，直接 commit 会再次抛错并
        # 掩盖原始错误。先回滚，再用一条干净的写事务记录失败状态。
        await db.rollback()
        try:
            doc = await db.get(AicloudKnowledgeDoc, doc_id)
            if doc is not None:
                doc.status = "failed"
                doc.error_message = str(e)[:500]
                await db.commit()
        except Exception:
            logger.exception(f"记录文档失败状态失败: {doc_id}")
        raise HTTPException(status_code=500, detail="文档处理失败，请稍后重试")


@router.post("/docs/{doc_id}/retry")
async def retry_document(
    doc_id: str,
    collection: str = Form("default"),
    db: AsyncSession = Depends(get_db),
    user_id: int = Depends(get_current_user_id),
):
    """重新解析并索引处理失败的文档。"""
    await check_aicloud_permission(user_id, db)

    result = await db.execute(
        select(AicloudKnowledgeDoc).where(
            AicloudKnowledgeDoc.id == doc_id,
            AicloudKnowledgeDoc.user_id == user_id,
        )
    )
    doc = result.scalar_one_or_none()
    if not doc:
        raise HTTPException(status_code=404, detail="文档不存在")
    if doc.status != "failed":
        raise HTTPException(status_code=400, detail="仅处理失败的文档可以重试")
    if not doc.file_path or not os.path.isfile(doc.file_path):
        doc.error_message = "源文件不存在，请删除后重新上传"
        await db.commit()
        raise HTTPException(status_code=404, detail=doc.error_message)

    doc.status = "processing"
    doc.error_message = None
    doc.chunk_count = 0
    await db.commit()

    try:
        chunk_count = await _index_document(db, doc, collection)
        return {
            "status": "success",
            "doc_id": doc.id,
            "filename": doc.filename,
            "chunk_count": chunk_count,
            "message": f"文档已重新处理，共 {chunk_count} 个文本块",
        }
    except HTTPException:
        raise
    except Exception as e:
        logger.exception(f"文档重试失败: {doc_id}")
        await db.rollback()
        try:
            doc = await db.get(AicloudKnowledgeDoc, doc_id)
            if doc is not None:
                doc.status = "failed"
                doc.error_message = str(e)[:500]
                await db.commit()
        except Exception:
            logger.exception(f"记录文档重试失败状态失败: {doc_id}")
        raise HTTPException(status_code=500, detail="文档处理失败，请稍后重试")


@router.get("/docs")
async def list_documents(
    collection: Optional[str] = "default",
    db: AsyncSession = Depends(get_db),
    user_id: int = Depends(get_current_user_id),
):
    """获取用户的知识库文档列表"""
    await check_aicloud_permission(user_id, db)
    
    query = select(AicloudKnowledgeDoc).where(
        AicloudKnowledgeDoc.user_id == user_id
    )
    if collection:
        # 不能 join 分块表：大文档的 embedding 字段有上百 MB，DISTINCT 会把
        # 整表读一遍。EXISTS 走 (doc_id, user_id) 索引，失败文档仍然保留。
        collection_exists = (
            select(AicloudKnowledgeChunk.id)
            .where(
                AicloudKnowledgeChunk.doc_id == AicloudKnowledgeDoc.id,
                AicloudKnowledgeChunk.user_id == user_id,
                AicloudKnowledgeChunk.collection == collection,
            )
            .exists()
        )
        query = query.where(
            or_(
                AicloudKnowledgeDoc.chunk_count.is_(None),
                AicloudKnowledgeDoc.chunk_count == 0,
                AicloudKnowledgeDoc.status == "failed",
                collection_exists,
            )
        )
    
    query = query.order_by(AicloudKnowledgeDoc.created_at.desc())
    result = await db.execute(query)
    docs = result.scalars().all()
    
    return [
        {
            "id": doc.id,
            "filename": doc.filename,
            "file_type": doc.file_type,
            "file_size": doc.file_size,
            "status": doc.status,
            "chunk_count": doc.chunk_count,
            "description": doc.description,
            "tags": doc.tags,
            "created_at": doc.created_at.isoformat() if doc.created_at else None,
            "error_message": doc.error_message,
        }
        for doc in docs
    ]


@router.delete("/docs/{doc_id}")
async def delete_document(
    doc_id: str,
    db: AsyncSession = Depends(get_db),
    user_id: int = Depends(get_current_user_id),
):
    """删除知识库文档及其所有分块"""
    await check_aicloud_permission(user_id, db)
    
    # 查找文档
    result = await db.execute(
        select(AicloudKnowledgeDoc).where(
            AicloudKnowledgeDoc.id == doc_id,
            AicloudKnowledgeDoc.user_id == user_id
        )
    )
    doc = result.scalar_one_or_none()
    
    if not doc:
        raise HTTPException(status_code=404, detail="文档不存在")
    
    # 先删数据库记录并提交，再删文件：commit 失败时记录仍在、文件未动，
    # 用户可以重试；反过来会出现「文件已删、记录还指向不存在文件」的坏状态。
    await db.delete(doc)
    await db.commit()

    if doc.file_path:
        try:
            storage_root = Path(KNOWLEDGE_STORAGE_PATH).resolve()
            file_path = Path(doc.file_path).resolve()
            # file_path 正常由上传流程拼在存储目录下，这里再校验一次，防止脏数据
            # 指向任意路径导致越界删除。
            if file_path.is_relative_to(storage_root) and file_path.exists():
                os.remove(file_path)
        except Exception as e:
            logger.warning(f"删除文件失败: {e}")
    
    return {"status": "success", "message": f"文档 {doc.filename} 已删除"}


def _rank_chunks(
    all_chunks: list,
    query_vector: list,
    top_k: int,
    min_score: float,
):
    """解析向量并排序，放到线程里执行以避免阻塞事件循环。"""
    import json

    from app.utils.aicloud.knowledge_processor import DocumentChunk

    chunks_with_vectors = []
    for chunk in all_chunks:
        try:
            vector = json.loads(chunk.embedding)
            doc_chunk = DocumentChunk(
                content=chunk.content,
                chunk_index=chunk.chunk_index,
                metadata={"doc_id": chunk.doc_id, "chunk_id": chunk.id},
                content_hash=chunk.content_hash or "",
            )
            chunks_with_vectors.append((doc_chunk, vector))
        except Exception as e:
            logger.warning(f"解析向量失败: {e}")
            continue

    return search_similar_chunks(
        query_vector,
        chunks_with_vectors,
        top_k=top_k,
        min_score=min_score,
    )


def _keyword_patterns(query: str) -> list[str]:
    """拆出用于 SQL LIKE 的关键词，并转义 LIKE 通配符。

    单字/短词也要保留：中文缺少分词时，查询里的单字往往就是有效关键词。
    之前只保留长度 >= 2 的词，遇到「图 1」这类查询会退回整句 `%图 1%`，
    与文档中的「图」无法命中，只能依赖更慢且不稳定的向量回退。
    """
    stripped = query.strip()
    terms = [term for term in re.split(r"\s+", stripped) if term]
    if not terms:
        terms = [stripped]
    patterns = []
    for term in terms[:6]:
        escaped = term.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
        patterns.append(f"%{escaped}%")
    return patterns


async def _run_search(
    request: KnowledgeSearchRequest,
    db: AsyncSession,
    user_id: int,
):
    query = request.query
    collection = request.collection

    try:
        query_vector = await get_embedding(query)
    except Exception as e:
        logger.error(f"查询向量化失败: {e}")
        if _embedding_key_missing(e):
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="文本向量化服务未配置：请先在「设置 → API Key 管理」中添加 SiliconFlow Key",
            )
        if _embedding_model_disabled(e):
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="文本向量化模型已被管理员禁用，请先在模型管理页启用后再检索",
            )
        raise HTTPException(status_code=500, detail="查询向量化失败")

    base_filter = (
        AicloudKnowledgeChunk.user_id == user_id,
        AicloudKnowledgeChunk.embedding.isnot(None),
    )
    chunk_query = select(AicloudKnowledgeChunk).where(*base_filter)
    if collection:
        chunk_query = chunk_query.where(AicloudKnowledgeChunk.collection == collection)

    # 先按文本命中缩小候选集：典型检索词直接出现在文档里，此时只需解析少量
    # embedding。没有关键词命中时再回退到近期片段的语义检索。
    keyword_query = chunk_query.where(
        or_(
            *[
                AicloudKnowledgeChunk.content.like(pattern, escape="\\")
                for pattern in _keyword_patterns(query)
            ]
        )
    ).order_by(text("rowid DESC")).limit(KEYWORD_CANDIDATE_LIMIT)
    result = await db.execute(keyword_query)
    all_chunks = result.scalars().all()

    if not all_chunks:
        # created_at 没有索引，按它排序会让 SQLite 重排整张含大字段的表。rowid 是
        # SQLite 的插入顺序，既能优先取到最新片段，又能直接反向扫描后截断。
        fallback_query = chunk_query.order_by(text("rowid DESC")).limit(
            MAX_SEARCH_CHUNKS
        )
        result = await db.execute(fallback_query)
        all_chunks = result.scalars().all()

    if not all_chunks:
        return {
            "query": query,
            "results": [],
            "message": "知识库为空",
        }

    similar_chunks = await asyncio.to_thread(
        _rank_chunks,
        all_chunks,
        query_vector,
        request.top_k,
        request.min_score,
    )

    doc_ids = list({chunk.metadata["doc_id"] for chunk, _ in similar_chunks})
    docs_result = await db.execute(
        select(AicloudKnowledgeDoc).where(AicloudKnowledgeDoc.id.in_(doc_ids))
    )
    docs_map = {doc.id: doc for doc in docs_result.scalars().all()}

    results = []
    for chunk, score in similar_chunks:
        doc = docs_map.get(chunk.metadata["doc_id"])
        results.append({
            "content": chunk.content,
            "similarity_score": round(score, 4),
            "filename": Path(doc.filename).name if doc and doc.filename else "Unknown",
            "doc_id": chunk.metadata["doc_id"],
            "chunk_index": chunk.chunk_index,
        })

    return {
        "query": query,
        "results": results,
        "total_found": len(results),
        "min_score": request.min_score,
        "scanned_chunks": len(all_chunks),
    }


@router.post("/search")
async def search_knowledge(
    request: KnowledgeSearchRequest,
    db: AsyncSession = Depends(get_db),
    user_id: int = Depends(get_current_user_id),
):
    """
    检索知识库

    1. 将查询文本向量化
    2. 在用户的知识库中检索最相似的文本块
    3. 返回相关文档片段
    """
    await check_aicloud_permission(user_id, db)

    if not request.query.strip():
        raise HTTPException(status_code=400, detail="查询文本不能为空")

    try:
        return await asyncio.wait_for(
            _run_search(request, db, user_id),
            timeout=SEARCH_TIMEOUT_SECONDS,
        )
    except asyncio.TimeoutError:
        logger.warning(
            "知识库检索超时 user_id=%s timeout=%ss",
            user_id,
            SEARCH_TIMEOUT_SECONDS,
        )
        raise HTTPException(
            status_code=status.HTTP_504_GATEWAY_TIMEOUT,
            detail="知识库检索超时，请稍后重试",
        )
