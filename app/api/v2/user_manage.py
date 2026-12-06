import logging

from fastapi import APIRouter, Depends, HTTPException, Query, status
from sqlalchemy import delete, func, select, update
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.orm import joinedload

from app.db.database import get_db
from app.db.models import (
    ConversationMessage,
    ImageGenerationHistory,
    ProjectSession,
    WorkflowHistory,
)
from app.models.agent_memory import AgentSession, ToolExecutionLog
from app.models.aicloud import (
    AicloudAuditLog,
    AicloudMessage,
    AicloudReview,
    AicloudSession,
)
from app.models.aicloud_knowledge import AicloudKnowledgeChunk, AicloudKnowledgeDoc
from app.models.file import File
from app.models.github_config import GithubUserConfig
from app.models.history import History
from app.models.Permission import Permission
from app.models.task import Task
from app.models.user import User
from app.schema.manageUser import *
from app.utils.cache import invalidate_user_cache
from app.utils.cache_decorator import invalidate_cache_by_prefix
from app.utils.permissions import is_admin, is_superadmin
from app.utils.security import hash_password, validate_password_strength, verify_token
from app.utils.security_audit import log_permission_change, log_sensitive_operation
from app.utils.token_denylist import revoke_user_tokens

logger = logging.getLogger(__name__)
router = APIRouter()


# 辅助函数 ====================

def _ensure_superadmin_scope(actor_level: str, target_level: str) -> None:
    """非超级管理员不得创建、提升、修改或删除超级管理员账号。

    仅校验 is_admin 时，管理员可以创建 superadmin 用户、把任意账号提升为
    superadmin，或重置/删除超管账号，从而绕过全部 superadmin 门禁。
    """
    if is_superadmin(target_level) and not is_superadmin(actor_level):
        raise HTTPException(status_code=403, detail="只有超级管理员可以管理超级管理员账号")


async def _get_user_with_permission(db: AsyncSession, user_id: int):
    """
    获取用户及其权限信息（带异常处理）
    
    Args:
        db: 数据库会话
        user_id: 用户 ID
    
    Returns:
        User: 用户对象
    
    Raises:
        HTTPException: 用户不存在时抛出 404
    """
    result = await db.execute(
        select(User).options(joinedload(User.permission)).where(User.id == user_id)
    )
    user = result.scalar()
    if not user:
        raise HTTPException(status_code=404, detail="用户不存在")
    return user


async def _purge_user_owned_data(db: AsyncSession, user_id: int) -> None:
    """显式清理用户在各业务表中的数据。

    User 的 ORM 关系只覆盖部分表：history/files/tasks 在 ORM 层未声明级联，
    直接删除 User 时 SQLAlchemy 会把子表外键置空并触发 NOT NULL 报错；
    aicloud 系列与 github 配置只有无 ondelete 的外键（MySQL 报约束错误），
    aicloud 知识库及 db/models 的历史表 user_id 为裸列（静默残留孤儿）。
    因此这里按外键依赖顺序逐表清理，再删除 User 本体。
    """
    # aicloud 消息通过会话关联用户，需在删除会话前清理
    owned_session_ids = select(AicloudSession.id).where(AicloudSession.user_id == user_id)
    await db.execute(
        delete(AicloudMessage).where(AicloudMessage.session_id.in_(owned_session_ids))
    )
    await db.execute(
        delete(AicloudKnowledgeChunk).where(AicloudKnowledgeChunk.user_id == user_id)
    )
    await db.execute(
        delete(AicloudKnowledgeDoc).where(AicloudKnowledgeDoc.user_id == user_id)
    )
    await db.execute(delete(AicloudSession).where(AicloudSession.user_id == user_id))
    await db.execute(
        delete(AicloudReview).where(
            (AicloudReview.requested_by == user_id) | (AicloudReview.reviewed_by == user_id)
        )
    )
    await db.execute(delete(AicloudAuditLog).where(AicloudAuditLog.user_id == user_id))
    # 工具执行日志无 ORM 关系且外键无 ondelete，需先于会话级联删除
    owned_agent_session_ids = select(AgentSession.id).where(AgentSession.user_id == user_id)
    await db.execute(
        delete(ToolExecutionLog).where(ToolExecutionLog.session_id.in_(owned_agent_session_ids))
    )
    await db.execute(delete(History).where(History.user_id == user_id))
    await db.execute(delete(Task).where(Task.user_id == user_id))
    await db.execute(delete(File).where(File.user_id == user_id))
    await db.execute(delete(GithubUserConfig).where(GithubUserConfig.user_id == user_id))

    # db 层历史表的 user_id 是字符串列，按字符串形式比对
    text_user_id = str(user_id)
    await db.execute(
        delete(ConversationMessage).where(ConversationMessage.user_id == text_user_id)
    )
    await db.execute(
        delete(ImageGenerationHistory).where(ImageGenerationHistory.user_id == text_user_id)
    )
    await db.execute(
        delete(WorkflowHistory).where(WorkflowHistory.user_id == text_user_id)
    )
    await db.execute(delete(ProjectSession).where(ProjectSession.user_id == text_user_id))


@router.get("/Controller/users", response_model=UserListResponse,
             summary="分页查询用户列表")
async def get_users(
        page: int = Query(1, ge=1, description="页码从1开始"),
        page_size: int = Query(10, ge=1, le=100, description="每页数据量，最大为100"),
        keyword: Optional[str] = Query(None, description="搜素关键词"),
        permission_level: Optional[str] = Query(None, pattern="^(normal|admin|superadmin)$", description="权限筛选"),
        sort_by: str = Query("created_at", pattern="^(id|username|email|created_at)$", description="排序字段"),
        sort_order: str = Query("desc", pattern="^(asc|desc)$", description="排序方向"),
        db: AsyncSession = Depends(get_db),
        token: dict = Depends(verify_token)
):
    """
    获取用户列表（支持分页、搜索、筛选、排序）
    - 权限要求：admin 或 superadmin（非超管不能修改/删除超管账号）
    - 用户名与邮箱均需唯一（存量重复账号保留）
    """
    # 权限检查（admin 和 superadmin 都可以管理用户）
    if not is_admin(token.get("permission_level", "")):
        raise HTTPException(status_code=403, detail="需要管理员权限")

    logger.info(f"管理员查询用户列表 | admin={token['sub']} | page={page} | page_size={page_size} | keyword={keyword or 'None'}")
    query = (select(User, Permission).outerjoin
             (Permission, User.id == Permission.user_id))
    if keyword:
        query = query.where(User.username.contains(keyword)
                            | User.email.contains(keyword))
    if permission_level:
        query = query.where(Permission.permission_level == permission_level)
    sort_column = {
        "id": User.id,
        "username": User.username,
        "email": User.email,
        "created_at": User.created_at
    }[sort_by]
    query = query.order_by(sort_column.desc()
                           if sort_order == "desc" else
                           sort_column.asc()
                           )
    count_query = select(func.count()).select_from(
        query.subquery()
    )
    total_result = await db.execute(count_query)
    total = total_result.scalar()
    offset = (page - 1) * page_size
    query = query.offset(offset).limit(page_size)
    result = await db.execute(query)
    rows = result.fetchall()
    users = []
    for user, permission in rows:
        users.append({
            "id": user.id,
            "username": user.username,
            "email": user.email,
            "permission_level": permission.permission_level if permission
            else "",
            "created_at": str(user.created_at)
        })
    return {
        "total": total,
        "users": users,
        "page": page,
        "page_size": page_size
    }


@router.post("/Controller/create_user", response_model=UserResponse,
             summary="创建新用户")
async def create_user(
        body: UserCreateRequest,
        db: AsyncSession = Depends(get_db),
        token: dict = Depends(verify_token)

):
    """
        创建新用户
        - 权限要求：admin 或 superadmin（非超管不能创建超管账号）
        - 用户名与邮箱均需唯一（存量重复账号不受影响，新建时查重）
        - 会自动创建关联的 Permission 记录
    """
    if not is_admin(token.get("permission_level", "")):
        raise HTTPException(status_code=403, detail="需要管理员权限")

    _ensure_superadmin_scope(token.get("permission_level", ""), body.permission_level)

    # 验证密码强度
    is_valid, message = validate_password_strength(body.password)
    if not is_valid:
        raise HTTPException(status_code=400, detail=message)
    
    result = await db.execute(select(User).where(User.email == body.email))
    if result.scalar():
        raise HTTPException(status_code=400, detail="邮箱已存在")
    result = await db.execute(select(User).where(User.username == body.username))
    if result.scalar():
        raise HTTPException(status_code=400, detail="用户名已存在")
    hashed_password = hash_password(body.password)
    new_user = User(
        username=body.username,
        email=body.email,
        hashed_password=hashed_password
    )
    db.add(new_user)
    await db.flush()
    new_permission = Permission(
        user_id=new_user.id,
        permission_level=body.permission_level,
    )
    db.add(new_permission)
    await db.commit()
    await db.refresh(new_user)
    logger.info(f"管理员创建用户 | admin={token['sub']} | user={new_user.username}({new_user.id})")
    return {
        "id": new_user.id,
        "username": new_user.username,
        "email": new_user.email,
        "permission_level": body.permission_level,
        "created_at": str(new_user.created_at),
    }


@router.patch("/Controller/update_user/{user_id}",
              response_model=UserResponse, summary="更改用户信息")
async def update_user(
        user_id: int,
        body: UserUpdateRequest,
        db: AsyncSession = Depends(get_db),
        token: dict = Depends(verify_token)
):
    """
    更新用户信息
    - 权限要求：admin 或 superadmin（非超管不能修改超管账号）
    - 不能修改当前登录用户
    - 用户名/邮箱唯一性检查（排除自己）
    """
    if not is_admin(token.get("permission_level", "")):
        raise HTTPException(status_code=403, detail="需要管理员权限")

    if user_id == int(token["sub"]):
        raise HTTPException(status_code=400, detail="不能修改当前登录用户")
    
    # 使用辅助函数获取用户
    user: User = await _get_user_with_permission(db, user_id)
    actor_level = token.get("permission_level", "")
    _ensure_superadmin_scope(
        actor_level, user.permission.permission_level if user.permission else "normal"
    )
    previous_permission_level = user.permission.permission_level if user.permission else "normal"
    if body.permission_level is not None:
        _ensure_superadmin_scope(actor_level, body.permission_level)
    if body.username is not None and body.username != user.username:
        result = await db.execute(
            select(User).where(
                User.username == body.username,
                User.id != user_id,
            )
        )
        if result.scalar():
            raise HTTPException(status_code=400, detail="用户名已存在")
        await db.execute(
            update(User).where(User.id == user_id).values(username=body.username)
        )
    if body.email is not None:
        result=await db.execute(
            select(User)
            .where(User.email == body.email, User.id != user_id)
        )
        if result.scalar():
            raise HTTPException(status_code=400, detail="邮箱已存在")
        await db.execute(update(User).
                         where(User.id == user_id).
                         values(email=body.email))
    if body.permission_level is not None:
        # 确保 Permission 记录存在
        if not user.permission:
            user.permission = Permission(user_id=user_id, permission_level="normal")
            db.add(user.permission)
            await db.flush()

        # 更新权限
        await db.execute(
            update(Permission).where(Permission.user_id == user_id).values(
                permission_level=body.permission_level
            )
        )

    await db.commit()
    await db.refresh(user)
    if user.permission:
        await db.refresh(user.permission)

    if body.permission_level is not None and previous_permission_level != body.permission_level:
        await log_permission_change(
            user_id, previous_permission_level, body.permission_level, int(token["sub"])
        )
    
    if body.email:
        await invalidate_user_cache(user.id)
    
    try:
        await invalidate_cache_by_prefix("profile")
    except Exception as e:
        logger.warning(f"用户缓存失效失败: {e}")
    
    logger.info(f"管理员更新用户 | admin={token['sub']} | user_id={user_id}")
    return {
        "id": user.id,
        "username": user.username,
        "email": user.email,
        "permission_level": user.permission.permission_level if user.permission else "normal",
        "created_at": str(user.created_at),
    }


@router.delete("/Controller/delete_user/{user_id}",
               status_code=status.HTTP_204_NO_CONTENT, summary="删除用户")
async def delete_user(
        user_id:int,
        db:AsyncSession=Depends(get_db),
        token:dict=Depends(verify_token)
):
    """
        删除用户
        - 权限要求：admin 或 superadmin（非超管不能删除超管账号）
        - 不能删除当前登录用户
        - 会级联删除 Permission 和关联的聊天记录
    """
    if not is_admin(token.get("permission_level", "")):
        raise HTTPException(status_code=403, detail="需要管理员权限")
    if user_id == int(token['sub']):
        raise HTTPException(status_code=400, detail="不能删除当前登录用户")
    
    # 使用辅助函数获取用户
    user = await _get_user_with_permission(db, user_id)
    _ensure_superadmin_scope(
        token.get("permission_level", ""),
        user.permission.permission_level if user.permission else "normal",
    )
    await db.execute(delete(Permission).where(Permission.user_id==user_id))
    await _purge_user_owned_data(db, user_id)
    await db.delete(user)
    await db.commit()
    await invalidate_user_cache(user.id)

    await log_sensitive_operation(int(token["sub"]), "delete_user", f"user:{user_id}")
    
    try:
        await invalidate_cache_by_prefix("profile")
    except Exception as e:
        logger.warning(f"用户缓存失效失败: {e}")
    
    logger.info(f"管理员删除用户 | admin={token['sub']} | user_id={user_id}")
    return {"detail": "用户已删除"}


@router.post("/Controller/{user_id}/reset-password", summary="重置用户密码")
async def reset_password(
        user_id:int,
        body:ResetPasswordRequest,
        db:AsyncSession=Depends(get_db),
        token:dict=Depends(verify_token)
):
    if not is_admin(token.get("permission_level", "")):
        raise HTTPException(status_code=403, detail="需要管理员权限")
    user = await _get_user_with_permission(db, user_id)
    _ensure_superadmin_scope(
        token.get("permission_level", ""),
        user.permission.permission_level if user.permission else "normal",
    )
    is_valid, message = validate_password_strength(body.new_password)
    if not is_valid:
        raise HTTPException(status_code=400, detail=message)
    await db.execute(
        update(User).where(User.id == user_id).values(
            hashed_password=hash_password(body.new_password)
        )
    )
    await db.commit()
    await invalidate_user_cache(user.id)

    # 密码已变更，旧 access/refresh token 必须一并失效；否则被盗 token 在
    # 剩余有效期内仍可访问。用户级签发下限比逐个 token 吊销更可靠。
    revoked = await revoke_user_tokens(user_id)
    if not revoked:
        logger.warning(f"重置密码后用户级 Token 吊销未生效（Redis 不可用） | user_id={user_id}")

    await log_sensitive_operation(int(token["sub"]), "reset_password", f"user:{user_id}")
    
    try:
        await invalidate_cache_by_prefix("profile")
    except Exception as e:
        logger.warning(f"用户缓存失效失败: {e}")
    
    logger.info(f"管理员重置密码 | admin={token['sub']} | user_id={user_id}")
    return {"success": True, "message": "密码已重置，请通知用户重新登录"}
