"""aicloud 审查队列权限回归测试

覆盖：
- 管理员可查看全局待审队列，mine=true 仍可只看自己
- 审批人不能审批自己提交的记录
- 其他管理员可以审批，落盘仍走沙箱路径校验
"""

import pytest
from fastapi import HTTPException

from app.api.v1 import aicloud as aicloud_api
from app.models.aicloud import AicloudReview
from app.schema.aicloud import ReviewActionRequest


@pytest.fixture(autouse=True)
async def _clean_reviews(test_db):
    from sqlalchemy import delete

    await test_db.execute(delete(AicloudReview))
    await test_db.commit()
    yield


async def _allow(*args, **kwargs):
    return True


def _review(
    review_id: str,
    requested_by: int,
    file_path: str = "/sandbox/1/workspace/a.txt",
    status_value: str = "pending",
):
    return AicloudReview(
        id=review_id,
        operation_type="write",
        file_path=file_path,
        content="hello",
        status=status_value,
        requested_by=requested_by,
        ai_filter_passed=True,
    )


async def test_get_reviews_returns_global_queue_for_admin(monkeypatch, test_db):
    """审批人需要看到其他管理员的待审记录。"""
    monkeypatch.setattr(aicloud_api, "check_aicloud_permission", _allow)
    test_db.add_all([_review("r1", requested_by=1), _review("r2", requested_by=2)])
    await test_db.commit()

    reviews = await aicloud_api.get_reviews(status_filter="pending", db=test_db, user_id=1)

    assert {review.id for review in reviews} == {"r1", "r2"}


async def test_get_reviews_mine_filters_to_own(monkeypatch, test_db):
    """需要只查看自己提交的审查时仍可显式过滤。"""
    monkeypatch.setattr(aicloud_api, "check_aicloud_permission", _allow)
    test_db.add_all([_review("r1", requested_by=1), _review("r2", requested_by=2)])
    await test_db.commit()

    reviews = await aicloud_api.get_reviews(
        status_filter="pending", mine=True, db=test_db, user_id=1
    )

    assert [review.id for review in reviews] == ["r1"]


async def test_approve_rejects_own_review(monkeypatch, test_db):
    """申请人不能自己点通过。"""
    monkeypatch.setattr(aicloud_api, "check_aicloud_permission", _allow)
    test_db.add(_review("r1", requested_by=1))
    await test_db.commit()

    with pytest.raises(HTTPException) as exc_info:
        await aicloud_api.approve_review_endpoint(
            ReviewActionRequest(review_id="r1"), db=test_db, user_id=1
        )

    assert exc_info.value.status_code == 403
    assert "自己" in exc_info.value.detail


async def test_approve_allows_other_admin_review(monkeypatch, test_db, tmp_path):
    """另一名管理员可以审批，写入的是申请人沙箱。"""
    from app.utils.aicloud.sandbox_operator import SandboxFileOperator

    monkeypatch.setattr(SandboxFileOperator, "SANDBOX_BASE_DIR", str(tmp_path))
    monkeypatch.setattr(aicloud_api, "check_aicloud_permission", _allow)

    target = tmp_path / "1" / "workspace" / "a.txt"
    test_db.add(_review("r1", requested_by=1, file_path=str(target)))
    await test_db.commit()

    result = await aicloud_api.approve_review_endpoint(
        ReviewActionRequest(review_id="r1"), db=test_db, user_id=2
    )

    assert result["status"] == "approved"
    assert target.read_text(encoding="utf-8") == "hello"


async def test_reject_rejects_own_review(monkeypatch, test_db):
    """申请人不能自己拒绝自己的记录。"""
    monkeypatch.setattr(aicloud_api, "check_aicloud_permission", _allow)
    test_db.add(_review("r1", requested_by=1))
    await test_db.commit()

    with pytest.raises(HTTPException) as exc_info:
        await aicloud_api.reject_review_endpoint(
            ReviewActionRequest(review_id="r1"), db=test_db, user_id=1
        )

    assert exc_info.value.status_code == 403


async def test_reject_allows_other_admin_review(monkeypatch, test_db):
    """另一名管理员可以拒绝。"""
    monkeypatch.setattr(aicloud_api, "check_aicloud_permission", _allow)
    test_db.add(_review("r1", requested_by=1))
    await test_db.commit()

    result = await aicloud_api.reject_review_endpoint(
        ReviewActionRequest(review_id="r1", reason="不合规"), db=test_db, user_id=2
    )

    assert result["status"] == "rejected"
    review = await test_db.get(AicloudReview, "r1")
    assert review.reviewed_by == 2
    assert review.status == "rejected"


async def test_approve_rejects_review_path_outside_sandbox(monkeypatch, test_db, tmp_path):
    """RQ1：被篡改到沙箱外的 file_path 必须被拒绝。"""
    from app.utils.aicloud.sandbox_operator import SandboxFileOperator

    monkeypatch.setattr(SandboxFileOperator, "SANDBOX_BASE_DIR", str(tmp_path))
    monkeypatch.setattr(aicloud_api, "check_aicloud_permission", _allow)

    outside = tmp_path.parent / "outside.txt"
    test_db.add(_review("r1", requested_by=1, file_path=str(outside)))
    await test_db.commit()

    with pytest.raises(HTTPException) as exc_info:
        await aicloud_api.approve_review_endpoint(
            ReviewActionRequest(review_id="r1"), db=test_db, user_id=2
        )

    assert exc_info.value.status_code == 403
    assert not outside.exists()


async def test_approve_rejects_already_resolved_review(monkeypatch, test_db):
    """GH5：已批准的审查不能再次批准。"""
    monkeypatch.setattr(aicloud_api, "check_aicloud_permission", _allow)
    test_db.add(_review("r1", requested_by=1, status_value="approved"))
    await test_db.commit()

    with pytest.raises(HTTPException) as exc_info:
        await aicloud_api.approve_review_endpoint(
            ReviewActionRequest(review_id="r1"), db=test_db, user_id=1
        )

    assert exc_info.value.status_code == 409


async def test_reject_rejects_already_resolved_review(monkeypatch, test_db):
    """GH5：已拒绝的审查不能再次拒绝。"""
    monkeypatch.setattr(aicloud_api, "check_aicloud_permission", _allow)
    test_db.add(_review("r1", requested_by=1, status_value="rejected"))
    await test_db.commit()

    with pytest.raises(HTTPException) as exc_info:
        await aicloud_api.reject_review_endpoint(
            ReviewActionRequest(review_id="r1"), db=test_db, user_id=1
        )

    assert exc_info.value.status_code == 409
