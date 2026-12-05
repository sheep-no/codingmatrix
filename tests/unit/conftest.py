"""
Pytest 配置 - 单元测试
"""
import pytest
import asyncio
import os
import sys
from typing import AsyncGenerator

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))

from sqlalchemy.ext.asyncio import AsyncSession, create_async_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

os.environ.setdefault("DATABASE_URL", "sqlite+aiosqlite:///./test_unit.db")
os.environ.setdefault("SECRET_KEY", "test-secret-key-for-testing")
os.environ.setdefault("SILICONFLOW_API_KEY", "test-key")

TEST_DATABASE_URL = "sqlite+aiosqlite:///:memory:"

test_engine = create_async_engine(
    TEST_DATABASE_URL,
    connect_args={"check_same_thread": False},
    poolclass=StaticPool,
)

TestAsyncSessionLocal = sessionmaker(
    bind=test_engine,
    class_=AsyncSession,
    expire_on_commit=False,
    autocommit=False,
    autoflush=False,
)


async def init_tables():
    """初始化测试数据库表"""
    from app.models.base import Base
    async with test_engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)


@pytest.fixture(scope="function", autouse=True)
async def setup_database():
    """设置测试数据库"""
    await init_tables()
    yield


@pytest.fixture(scope="function", autouse=True)
def reset_rate_limiter():
    """每个测试前清空限流计数。

    39fa 新增的端点用例在单个 60 秒窗口内会超过自定义限流端点阈值
    （如 /api/v1/pptx 60 次/60 秒）和 slowapi 全局阈值（100 次/分钟），
    导致后续用例误吃 429。限流逻辑本身由 test_rate_limiter.py 用独立实例
    覆盖，这里仅隔离共享单例的状态。
    """
    from app.middleware.rate_limiter import rate_limiter
    from app.utils.rate_limiter import limiter

    with rate_limiter._lock:
        rate_limiter._history.clear()
    limiter.reset()
    yield


@pytest.fixture(scope="function")
async def test_db() -> AsyncGenerator[AsyncSession, None]:
    """创建测试数据库会话"""
    async with TestAsyncSessionLocal() as session:
        yield session
        await session.rollback()
        await session.close()


@pytest.fixture(scope="function")
async def test_user(test_db: AsyncSession):
    """创建测试用户"""
    from app.models.user import User
    from app.models.Permission import Permission

    existing = await test_db.get(User, 1)
    if existing:
        yield existing
        return

    permission = Permission(user_id=1, permission_level="normal")
    test_db.add(permission)

    user = User(
        id=1,
        username="testuser",
        email="test@example.com",
        hashed_password="$2b$12$test_hash",
    )
    test_db.add(user)

    await test_db.commit()
    await test_db.refresh(user)

    yield user

    try:
        await test_db.delete(user)
        await test_db.delete(permission)
        await test_db.commit()
    except:
        pass
