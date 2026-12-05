"""
PPT API 端点单元测试

覆盖 10 个此前无测试的端点：
- POST /api/v1/pptx/generate (同步生成)
- GET  /api/v1/pptx/download/{ppt_id} (下载)
- POST /api/v1/pptx/{task_id}/update (增量更新)
- POST /api/v1/pptx/{task_id}/modify (视觉修改)
- GET  /api/v1/pptx/{task_id}/analyze (分析)
- GET  /api/v1/pptx/templates (模板列表)
- GET  /api/v1/pptx/history (历史记录)
- DELETE /api/v1/pptx/history/{task_id} (删除历史)
- GET  /api/v1/pptx/history/stats (统计)
- POST /api/v1/generate-text (仅大纲)
"""
import json
import os
import sys
import time
import uuid

import pytest
from types import SimpleNamespace
from unittest.mock import patch, AsyncMock, MagicMock
from fastapi.testclient import TestClient

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))

from app.main import app
from app.utils.security import verify_token


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

@pytest.fixture(autouse=True)
def _override_auth():
    """覆盖认证，跳过真实鉴权"""
    app.dependency_overrides[verify_token] = lambda: {"sub": "test_user", "role": "user"}
    yield
    app.dependency_overrides.clear()


@pytest.fixture
def client():
    return TestClient(app)


@pytest.fixture
def tmp_output(tmp_path):
    """临时 PPT 输出目录（含归属注册目录）"""
    owner_dir = tmp_path / ".owners"
    owner_dir.mkdir(parents=True, exist_ok=True)
    with (
        patch("app.api.v1.aiGeneratorPptx.PPT_OUTPUT_DIR", tmp_path),
        patch("app.api.v1.aiGeneratorPptx.PPT_OWNER_DIR", owner_dir),
    ):
        yield tmp_path


@pytest.fixture
def sample_outline():
    return {
        "title": "AI 发展趋势",
        "slides": [
            {"type": "cover", "title": "AI 发展趋势", "bullets": [], "image_keywords": "AI technology"},
            {"type": "content", "title": "概述", "bullets": ["要点1", "要点2"], "image_keywords": ""},
            {"type": "end", "title": "谢谢", "bullets": [], "image_keywords": ""},
        ],
    }


@pytest.fixture
def mock_outline_obj():
    """模拟 PPTAgent.generate_outline 返回的 PresentationOutline 对象"""
    from app.agent.ppt_agent import PresentationOutline, SlideOutline
    return PresentationOutline(
        title="AI 发展趋势",
        slides=[
            SlideOutline(type="cover", title="AI 发展趋势", bullets=[], image_keywords=["AI", "technology"], notes=""),
            SlideOutline(type="content", title="概述", bullets=["要点1"], image_keywords=[], notes=""),
            SlideOutline(type="end", title="谢谢", bullets=[], image_keywords=[], notes=""),
        ],
    )


def _create_pptx_file(path):
    """创建一个最小可用的 PPTX 文件"""
    from pptx import Presentation
    from pptx.util import Inches
    prs = Presentation()
    slide = prs.slides.add_slide(prs.slide_layouts[0])
    slide.shapes.title.text = "Test"
    prs.save(str(path))


def _register_owner(output_dir, ppt_id, user_id="test_user"):
    """写入归属文件，user_id 与测试 token 的 sub 一致"""
    owner_dir = output_dir / ".owners"
    owner_dir.mkdir(parents=True, exist_ok=True)
    (owner_dir / f"{ppt_id}.json").write_text(
        json.dumps({"ppt_id": ppt_id, "user_id": str(user_id)}),
        encoding="utf-8",
    )


# ===========================================================================
# 1. POST /api/v1/pptx/generate (同步生成)
# ===========================================================================

class TestGeneratePptSync:
    """同步生成端点测试"""

    @patch("app.api.v1.aiGeneratorPptx.generate_pptx_file_enhanced", new_callable=AsyncMock)
    @patch("app.api.v1.aiGeneratorPptx.generate_ppt_outline", new_callable=AsyncMock)
    def test_generate_pptx_success(self, mock_outline, mock_enhanced, client, tmp_output, sample_outline):
        mock_outline.return_value = sample_outline
        mock_enhanced.return_value = None
        resp = client.post("/api/v1/pptx/generate", json={
            "topic": "AI 发展趋势",
            "slide_count": 5,
            "output_format": "pptx",
        })
        assert resp.status_code == 200
        data = resp.json()
        assert data["status"] == "completed"
        assert "download_url" in data
        assert "preview_url" in data

    @patch("app.api.v1.aiGeneratorPptx.generate_html_ppt", new_callable=AsyncMock)
    @patch("app.api.v1.aiGeneratorPptx.generate_ppt_outline", new_callable=AsyncMock)
    def test_generate_html_success(self, mock_outline, mock_html, client, tmp_output, sample_outline):
        mock_outline.return_value = sample_outline
        mock_html.return_value = None
        resp = client.post("/api/v1/pptx/generate", json={
            "topic": "测试",
            "slide_count": 5,
            "output_format": "html",
        })
        assert resp.status_code == 200
        assert resp.json()["output_format"] == "html"

    @patch("app.api.v1.aiGeneratorPptx.generate_ppt_outline", new_callable=AsyncMock)
    def test_generate_outline_failure(self, mock_outline, client, tmp_output):
        mock_outline.side_effect = RuntimeError("LLM 调用失败")
        resp = client.post("/api/v1/pptx/generate", json={
            "topic": "测试",
            "slide_count": 5,
        })
        assert resp.status_code == 500

    def test_generate_validation_error(self, client):
        """缺少必填字段 topic"""
        resp = client.post("/api/v1/pptx/generate", json={"slide_count": 5})
        assert resp.status_code == 422


# ===========================================================================
# 2. GET /api/v1/pptx/download/{ppt_id}
# ===========================================================================

class TestDownloadPpt:
    """下载端点测试"""

    def test_download_pptx_success(self, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)
        resp = client.get(f"/api/v1/pptx/download/{ppt_id}")
        assert resp.status_code == 200
        assert resp.headers["content-type"] == "application/vnd.openxmlformats-officedocument.presentationml.presentation"

    def test_download_not_found(self, client, tmp_output):
        resp = client.get(f"/api/v1/pptx/download/{uuid.uuid4()}")
        assert resp.status_code == 404

    def test_download_html_format(self, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        (tmp_output / f"{ppt_id}.html").write_text("<html>test</html>")
        _register_owner(tmp_output, ppt_id)
        resp = client.get(f"/api/v1/pptx/download/{ppt_id}?format=html")
        assert resp.status_code == 200
        assert "text/html" in resp.headers["content-type"]

    def test_download_path_traversal_rejected(self, client, tmp_output):
        """路径穿越应被拒绝（ppt_id 包含 ../）"""
        resp = client.get("/api/v1/pptx/download/../../../etc/passwd")
        # 404 或 422，取决于路由匹配
        assert resp.status_code in (404, 422)

    @pytest.mark.parametrize(
        ("path", "method"),
        [
            ("/api/v1/pptx/download/{ppt_id}", "get"),
            ("/api/v1/pptx/{ppt_id}/slides", "get"),
            ("/api/v1/pptx/download/{ppt_id}/pdf", "get"),
        ],
    )
    def test_non_uuid_ppt_id_rejected_before_file_access(self, client, tmp_output, path, method):
        """非 UUID 的 ppt_id 必须在读写文件前被拒绝（防路径穿越）。"""
        resp = getattr(client, method)(path.format(ppt_id="not-a-uuid"))

        assert resp.status_code == 400


# ===========================================================================
# 3. POST /api/v1/pptx/{task_id}/update
# ===========================================================================

class TestUpdatePpt:
    """增量更新端点测试"""

    @patch("app.api.v1.aiGeneratorPptx.task_manager.create_task", new_callable=AsyncMock)
    @patch("app.api.v1.aiGeneratorPptx.generate_ppt_outline", new_callable=AsyncMock)
    def test_update_success(self, mock_outline, mock_create, client, tmp_output, sample_outline):
        task_id = str(uuid.uuid4())
        # 创建中间状态 JSON
        with open(tmp_output / f"{task_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _register_owner(tmp_output, task_id)

        mock_outline.return_value = sample_outline
        mock_create.return_value = str(uuid.uuid4())

        resp = client.post(f"/api/v1/pptx/{task_id}/update", json={
            "topic": "新增市场分析章节",
            "slide_count": 5,
        })
        assert resp.status_code == 200
        data = resp.json()
        assert "task_id" in data

    def test_update_no_intermediate_state(self, client, tmp_output):
        """没有中间状态文件时返回 404"""
        resp = client.post(f"/api/v1/pptx/{uuid.uuid4()}/update", json={
            "topic": "测试",
            "slide_count": 5,
        })
        assert resp.status_code == 404

    def test_update_validation_error(self, client, tmp_output, sample_outline):
        task_id = str(uuid.uuid4())
        with open(tmp_output / f"{task_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        # 缺少 topic
        resp = client.post(f"/api/v1/pptx/{task_id}/update", json={"slide_count": 5})
        assert resp.status_code == 422


# ===========================================================================
# 4. POST /api/v1/pptx/{task_id}/modify
# ===========================================================================

class TestModifyPpt:
    """视觉修改端点测试"""

    @patch("app.utils.pptx.visual_modifier.modify_ppt_visual", new_callable=AsyncMock)
    def test_modify_success(self, mock_modify, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)
        (tmp_output / f"{ppt_id}_slides.json").write_text(
            '{"title": "季度复盘", "slides": [{"title": "内容页"}]}',
            encoding="utf-8",
        )

        mock_modify.return_value = {
            "success": True,
            "message": "修改完成",
            "intent": None,
            "analysis": None,
            "preview_count": 0,
        }

        resp = client.post(f"/api/v1/pptx/{ppt_id}/modify", json={
            "user_input": "把标题改成红色",
        })
        assert resp.status_code == 200
        assert resp.json()["success"] is True
        new_task_id = resp.json()["task_id"]
        assert (tmp_output / f"{new_task_id}_slides.json").exists()

    @patch("app.api.v1.aiGeneratorPptx.persist_get_ppt_quality_report", new_callable=AsyncMock)
    @patch("app.utils.pptx.visual_modifier.modify_ppt_visual", new_callable=AsyncMock)
    def test_modify_preserves_source_outline_metadata(
        self, mock_modify, mock_report, client, tmp_output
    ):
        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id, user_id="1")
        (tmp_output / f"{ppt_id}_slides.json").write_text(
            '{"title": "季度复盘", "slides": [{"title": "内容页"}]}',
            encoding="utf-8",
        )
        mock_modify.return_value = {
            "success": True,
            "message": "修改完成",
            "intent": None,
            "analysis": None,
            "preview_count": 0,
        }
        mock_report.return_value = SimpleNamespace(
            outline_id="outline-source",
            outline_version=3,
            quality_mode="refined",
        )
        app.dependency_overrides[verify_token] = lambda: {"sub": "1", "role": "user"}

        resp = client.post(f"/api/v1/pptx/{ppt_id}/modify", json={
            "user_input": "把标题改成红色",
        })

        assert resp.status_code == 200
        new_task_id = resp.json()["task_id"]
        copied = json.loads((tmp_output / f"{new_task_id}_slides.json").read_text(encoding="utf-8"))
        assert copied["outline_id"] == "outline-source"
        assert copied["outline_version"] == 3
        assert copied["quality_mode"] == "refined"

    @patch("app.api.v1.aiGeneratorPptx.persist_get_ppt_quality_report", new_callable=AsyncMock)
    @patch("app.utils.pptx.visual_modifier.modify_ppt_visual", new_callable=AsyncMock)
    def test_direct_modify_updates_snapshot_content(
        self, mock_modify, mock_report, client, tmp_output
    ):
        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id, user_id="1")
        (tmp_output / f"{ppt_id}_slides.json").write_text(
            json.dumps({
                "title": "季度复盘",
                "slides": [{
                    "id": "slide-2",
                    "title": "原内容页",
                    "content_blocks": [{"content": "原正文"}],
                }],
            }),
            encoding="utf-8",
        )
        mock_modify.return_value = {
            "success": True,
            "message": "修改完成",
            "intent": None,
            "analysis": None,
            "preview_count": 0,
        }
        mock_report.return_value = SimpleNamespace(
            outline_id="outline-source",
            outline_version=3,
            quality_mode="standard",
        )
        app.dependency_overrides[verify_token] = lambda: {"sub": "1", "role": "user"}

        resp = client.post(f"/api/v1/pptx/{ppt_id}/modify", json={
            "user_input": "第2页：把标题改成「新的内容页」",
            "analyze_before_modify": False,
        })

        assert resp.status_code == 200
        new_task_id = resp.json()["task_id"]
        copied = json.loads((tmp_output / f"{new_task_id}_slides.json").read_text(encoding="utf-8"))
        assert copied["slides"][0]["title"] == "新的内容页"

    def test_derived_quality_report_uses_snapshot_outline_metadata(
        self, client, tmp_output, sample_outline
    ):
        from app.api.v1 import aiGeneratorPptx as pptx

        ppt_id = str(uuid.uuid4())
        _register_owner(tmp_output, ppt_id)
        (tmp_output / f"{ppt_id}_slides.json").write_text(
            json.dumps({
                "outline_id": "outline-source",
                "outline_version": 2,
                "quality_mode": "refined",
                "slides": sample_outline["slides"],
            }),
            encoding="utf-8",
        )

        report = pptx._derive_quality_report(ppt_id, {"sub": "test_user"})

        assert report["outline_id"] == "outline-source"
        assert report["outline_version"] == 2
        assert report["quality_mode"] == "refined"

    def test_derived_quality_report_keeps_missing_outline_empty(
        self, client, tmp_output
    ):
        from app.api.v1 import aiGeneratorPptx as pptx

        ppt_id = str(uuid.uuid4())
        _register_owner(tmp_output, ppt_id)
        (tmp_output / f"{ppt_id}_slides.json").write_text(
            json.dumps({
                "title": "无大纲旧成品",
                "slides": [{
                    "id": "slide-1",
                    "title": "封面",
                    "content_blocks": [{"content": "封面副标题"}],
                }],
            }),
            encoding="utf-8",
        )

        report = pptx._derive_quality_report(ppt_id, {"sub": "test_user"})

        assert report["outline_id"] is None

    def test_modify_rejects_blank_input(self, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        resp = client.post(f"/api/v1/pptx/{ppt_id}/modify", json={"user_input": "   "})

        assert resp.status_code == 400

    def test_modify_pptx_not_found(self, client, tmp_output):
        resp = client.post(f"/api/v1/pptx/{uuid.uuid4()}/modify", json={
            "user_input": "修改颜色",
        })
        assert resp.status_code == 404

    @patch("app.utils.pptx.visual_modifier.modify_ppt_visual", new_callable=AsyncMock)
    def test_modify_failure(self, mock_modify, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        mock_modify.return_value = {"success": False, "message": "修改失败"}

        resp = client.post(f"/api/v1/pptx/{ppt_id}/modify", json={
            "user_input": "修改",
        })
        assert resp.status_code == 200
        assert resp.json()["success"] is False

    @patch("app.utils.pptx.visual_modifier.modify_ppt_visual", new_callable=AsyncMock)
    def test_modify_exception(self, mock_modify, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        mock_modify.side_effect = RuntimeError("内部错误")

        resp = client.post(f"/api/v1/pptx/{ppt_id}/modify", json={
            "user_input": "修改",
        })
        assert resp.status_code == 500


# ===========================================================================
# 5. GET /api/v1/pptx/{task_id}/analyze
# ===========================================================================

class TestAnalyzePpt:
    """分析端点测试"""

    @patch("app.utils.pptx.visual_modifier.analyze_ppt_for_modification", new_callable=AsyncMock)
    def test_analyze_success(self, mock_analyze, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        mock_analyze.return_value = {
            "success": True,
            "slides_analyzed": 3,
            "analysis": {"layout": "standard"},
        }

        resp = client.get(f"/api/v1/pptx/{ppt_id}/analyze")
        assert resp.status_code == 200
        assert resp.json()["success"] is True
        call_kwargs = mock_analyze.call_args.kwargs
        assert call_kwargs["start_slide"] == 1
        assert call_kwargs["max_slides"] == 2
        assert resp.json()["page_size"] == 2

    @patch("app.utils.pptx.visual_modifier.analyze_ppt_for_modification", new_callable=AsyncMock)
    def test_analyze_custom_page_and_cap(self, mock_analyze, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)
        mock_analyze.return_value = {"success": True}

        resp = client.get(
            f"/api/v1/pptx/{ppt_id}/analyze?start_slide=3&max_slides=99"
        )

        assert resp.status_code == 200
        call_kwargs = mock_analyze.call_args.kwargs
        assert call_kwargs["start_slide"] == 3
        assert call_kwargs["max_slides"] == 2

    def test_analyze_not_found(self, client, tmp_output):
        resp = client.get(f"/api/v1/pptx/{uuid.uuid4()}/analyze")
        assert resp.status_code == 404

    def test_analyze_timeout_returns_readable_504(self, client, tmp_output, monkeypatch):
        import asyncio

        import app.api.v1.aiGeneratorPptx as pptx_module

        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        async def _slow(**_kwargs):
            await asyncio.sleep(1)

        monkeypatch.setattr(
            "app.utils.pptx.visual_modifier.analyze_ppt_for_modification", _slow
        )
        monkeypatch.setattr(pptx_module, "PPT_ANALYZE_TIMEOUT_SECONDS", 0.05)

        resp = client.get(f"/api/v1/pptx/{ppt_id}/analyze")

        assert resp.status_code == 504
        assert "分析超时" in resp.json()["message"]

    @patch("app.utils.pptx.visual_modifier.analyze_ppt_for_modification", new_callable=AsyncMock)
    def test_analyze_with_slide_number(self, mock_analyze, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        mock_analyze.return_value = {"success": True}

        resp = client.get(f"/api/v1/pptx/{ppt_id}/analyze?slide_number=2")
        assert resp.status_code == 200
        mock_analyze.assert_called_once()
        call_kwargs = mock_analyze.call_args
        assert call_kwargs.kwargs.get("slide_number") == 2 or call_kwargs[1].get("slide_number") == 2


# ===========================================================================
# 6. GET /api/v1/pptx/templates
# ===========================================================================

class TestListTemplates:
    """模板列表端点测试"""

    def test_list_templates_success(self, client):
        resp = client.get("/api/v1/pptx/templates")
        assert resp.status_code == 200
        data = resp.json()
        assert "templates" in data
        assert len(data["templates"]) > 0
        # 每个模板应有 id 和 name
        for tpl in data["templates"]:
            assert "id" in tpl
            assert "name" in tpl

    def test_list_templates_with_category(self, client):
        resp = client.get("/api/v1/pptx/templates?category=business")
        assert resp.status_code == 200
        templates = resp.json()["templates"]
        assert templates
        # 过滤应返回真子集，且每项分类与查询一致（id 前缀与分类无对应关系）
        all_templates = client.get("/api/v1/pptx/templates").json()["templates"]
        assert len(templates) < len(all_templates)
        for tpl in templates:
            assert tpl["category"] == "business"


# ===========================================================================
# 7. GET /api/v1/pptx/history
# ===========================================================================

class TestListHistory:
    """历史记录端点测试"""

    def test_history_empty(self, client, tmp_output):
        resp = client.get("/api/v1/pptx/history")
        assert resp.status_code == 200
        data = resp.json()
        assert data["records"] == []
        assert data["total"] == 0

    def test_history_with_records(self, client, tmp_output, sample_outline):
        # 创建一个快照文件
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        resp = client.get("/api/v1/pptx/history")
        assert resp.status_code == 200
        data = resp.json()
        assert data["total"] == 1
        record = data["records"][0]
        assert record["task_id"] == ppt_id
        assert record["ppt_id"] == ppt_id
        assert record["id"] == ppt_id
        # 3 页内容 + 封面，历史展示成品总页数
        assert record["slide_count"] == 4
        assert record["file_size_bytes"] > 0
        assert record["created_at"]
        assert record["status"] == "completed"
        assert record["download_url"] == (
            f"/api/v1/pptx/download/{ppt_id}?format=pptx"
        )
        assert record["detail_url"] == f"/api/v1/pptx/history/{ppt_id}"
        assert record["preview_url"] == (
            f"/api/v1/pptx/preview/{ppt_id}?format=pptx"
        )

    def test_history_pagination(self, client, tmp_output, sample_outline):
        # 创建 3 个快照
        for _ in range(3):
            ppt_id = str(uuid.uuid4())
            with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
                json.dump(sample_outline["slides"], f)
            _register_owner(tmp_output, ppt_id)

        resp = client.get("/api/v1/pptx/history?page=1&page_size=2")
        assert resp.status_code == 200
        data = resp.json()
        assert data["total"] == 3
        assert len(data["records"]) == 2

    def test_history_limit_caps_records(self, client, tmp_output, sample_outline):
        for _ in range(5):
            ppt_id = str(uuid.uuid4())
            with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
                json.dump(sample_outline["slides"], f)
            _register_owner(tmp_output, ppt_id)

        data = client.get("/api/v1/pptx/history?limit=2").json()
        assert data["total"] == 5
        assert len(data["records"]) == 2

    def test_history_orders_by_time_and_limit_keeps_page(
        self, client, tmp_output, sample_outline
    ):
        task_ids = []
        for index in range(4):
            ppt_id = str(uuid.uuid4())
            task_ids.append(ppt_id)
            snapshot = tmp_output / f"{ppt_id}_slides.json"
            with open(snapshot, "w") as f:
                json.dump(sample_outline["slides"], f)
            os.utime(snapshot, (1_700_000_000 + index, 1_700_000_000 + index))
            _register_owner(tmp_output, ppt_id)

        first_page = client.get("/api/v1/pptx/history?limit=2&page=1").json()
        second_page = client.get("/api/v1/pptx/history?limit=2&page=2").json()

        expected = task_ids[::-1]
        assert [r["task_id"] for r in first_page["records"]] == expected[:2]
        assert [r["task_id"] for r in second_page["records"]] == expected[2:]

    def test_history_without_pptx_has_no_download_url(
        self, client, tmp_output, sample_outline
    ):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _register_owner(tmp_output, ppt_id)

        record = client.get("/api/v1/pptx/history").json()["records"][0]
        assert record["status"] == "failed"
        assert record["file_size_bytes"] == 0
        assert record["download_url"] is None

    def test_history_prefers_running_task_status(
        self, client, tmp_output, sample_outline, monkeypatch
    ):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _register_owner(tmp_output, ppt_id)

        async def _statuses(_db, task_ids, _user_id):
            assert ppt_id in task_ids
            return {
                ppt_id: {
                    "status": "running",
                    "error_message": None,
                    "progress": 20,
                    "progress_message": "正在生成 PPT 大纲...",
                }
            }

        monkeypatch.setattr(
            "app.api.v1.aiGeneratorPptx._load_ppt_task_statuses",
            _statuses,
        )

        record = client.get("/api/v1/pptx/history").json()["records"][0]
        assert record["status"] == "running"
        assert record["has_file"] is False
        assert record["progress"] == 20
        assert record["progress_message"] == "正在生成 PPT 大纲..."
        assert record["download_url"] is None

    def test_history_exposes_outline_metadata(
        self, client, tmp_output, sample_outline, monkeypatch
    ):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _register_owner(tmp_output, ppt_id)

        async def _statuses(_db, _task_ids, _user_id):
            return {
                ppt_id: {
                    "status": "success",
                    "error_message": None,
                    "progress": 100,
                    "progress_message": "生成完成",
                    "outline_id": "outline-history",
                    "outline_version": 2,
                }
            }

        monkeypatch.setattr(
            "app.api.v1.aiGeneratorPptx._load_ppt_task_statuses",
            _statuses,
        )

        record = client.get(f"/api/v1/pptx/history/{ppt_id}").json()
        assert record["outline_id"] == "outline-history"
        assert record["outline_version"] == 2

    def test_history_exposes_failed_task_error(
        self, client, tmp_output, sample_outline, monkeypatch
    ):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _register_owner(tmp_output, ppt_id)

        async def _statuses(_db, _task_ids, _user_id):
            return {
                ppt_id: {
                    "status": "failed",
                    "error_message": "模型调用失败",
                    "progress": 20,
                    "progress_message": "PPT 生成失败",
                }
            }

        monkeypatch.setattr(
            "app.api.v1.aiGeneratorPptx._load_ppt_task_statuses",
            _statuses,
        )

        record = client.get(f"/api/v1/pptx/history/{ppt_id}").json()
        assert record["status"] == "failed"
        assert record["error_message"] == "模型调用失败"

    def test_history_hides_prompt_sized_legacy_title(self, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w", encoding="utf-8") as f:
            json.dump(
                [{"title": "已有 PPT 大纲内容：" + "x" * 300, "content": ["a"]}],
                f,
            )
        _register_owner(tmp_output, ppt_id)

        record = client.get("/api/v1/pptx/history").json()["records"][0]
        assert record["title"] == "未命名"


# ===========================================================================
# 7.1 GET /api/v1/pptx/history/{ppt_id}
# ===========================================================================

class TestPptHistoryDetail:
    """单条历史详情端点测试"""

    def test_detail_returns_metadata_and_download_url(
        self, client, tmp_output, sample_outline
    ):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(
                {
                    "title": "Kubernetes 基础架构概览",
                    "slides": sample_outline["slides"],
                },
                f,
            )
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        resp = client.get(f"/api/v1/pptx/history/{ppt_id}")
        assert resp.status_code == 200
        data = resp.json()
        assert data["ppt_id"] == ppt_id
        assert data["task_id"] == ppt_id
        assert data["title"] == "Kubernetes 基础架构概览"
        # 3 页内容 + 封面，历史展示成品总页数
        assert data["slide_count"] == 4
        assert data["file_size_bytes"] > 0
        assert data["created_at"]
        assert data["status"] == "completed"
        assert data["download_url"] == (
            f"/api/v1/pptx/download/{ppt_id}?format=pptx"
        )

    def test_detail_missing_record_returns_404(self, client, tmp_output):
        resp = client.get(f"/api/v1/pptx/history/{uuid.uuid4()}")
        assert resp.status_code == 404

    def test_detail_foreign_record_returns_403(self, client, tmp_output):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump([], f)
        _register_owner(tmp_output, ppt_id, user_id="other_user")
        resp = client.get(f"/api/v1/pptx/history/{ppt_id}")
        assert resp.status_code == 403


# ===========================================================================
# 8. DELETE /api/v1/pptx/history/{task_id}
# ===========================================================================

class TestDeleteHistory:
    """删除历史端点测试"""

    def test_delete_success(self, client, tmp_output, sample_outline):
        ppt_id = str(uuid.uuid4())
        # 创建 JSON + PPTX
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        resp = client.delete(f"/api/v1/pptx/history/{ppt_id}")
        assert resp.status_code == 200
        assert resp.json()["success"] is True
        # 文件应被删除
        assert not (tmp_output / f"{ppt_id}_slides.json").exists()
        assert not (tmp_output / f"{ppt_id}.pptx").exists()

    def test_delete_not_found(self, client, tmp_output):
        resp = client.delete(f"/api/v1/pptx/history/{uuid.uuid4()}")
        assert resp.status_code == 404

    def test_delete_cleans_all_formats(self, client, tmp_output, sample_outline):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        (tmp_output / f"{ppt_id}.html").write_text("<html>")
        (tmp_output / f"{ppt_id}.md").write_text("# md")
        _register_owner(tmp_output, ppt_id)

        resp = client.delete(f"/api/v1/pptx/history/{ppt_id}")
        assert resp.status_code == 200
        assert not (tmp_output / f"{ppt_id}.html").exists()
        assert not (tmp_output / f"{ppt_id}.md").exists()

    def test_delete_can_be_restored(self, client, tmp_output, sample_outline):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        deleted = client.delete(f"/api/v1/pptx/history/{ppt_id}")
        trash_id = deleted.json()["trash_id"]
        assert not (tmp_output / f"{ppt_id}_slides.json").exists()

        restored = client.post(f"/api/v1/pptx/history/restore/{trash_id}")
        assert restored.status_code == 200
        assert restored.json()["task_id"] == ppt_id
        assert (tmp_output / f"{ppt_id}_slides.json").exists()
        assert (tmp_output / f"{ppt_id}.pptx").exists()
        assert (tmp_output / ".owners" / f"{ppt_id}.json").exists()

    def test_delete_purges_expired_trash(self, client, tmp_output, sample_outline):
        expired_trash = tmp_output / ".trash" / ("a" * 32)
        expired_trash.mkdir(parents=True)
        (expired_trash / "stale.pptx").write_bytes(b"stale")
        old_mtime = time.time() - 25 * 60 * 60
        os.utime(expired_trash, (old_mtime, old_mtime))

        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _register_owner(tmp_output, ppt_id)

        resp = client.delete(f"/api/v1/pptx/history/{ppt_id}")
        assert resp.status_code == 200
        assert not expired_trash.exists()


# ===========================================================================
# 9. GET /api/v1/pptx/history/stats
# ===========================================================================

class TestPptStats:
    """统计端点测试"""

    def test_stats_empty(self, client, tmp_output):
        resp = client.get("/api/v1/pptx/history/stats")
        assert resp.status_code == 200
        data = resp.json()
        assert data["total"] == 0
        assert data["completed"] == 0

    def test_stats_with_files(self, client, tmp_output, sample_outline):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _create_pptx_file(tmp_output / f"{ppt_id}.pptx")
        _register_owner(tmp_output, ppt_id)

        resp = client.get("/api/v1/pptx/history/stats")
        assert resp.status_code == 200
        data = resp.json()
        assert data["total"] == 1
        assert data["completed"] == 1

    def test_stats_never_counts_completed_above_total(self, client, tmp_output, sample_outline):
        slides_only = str(uuid.uuid4())
        pptx_only = str(uuid.uuid4())
        with open(tmp_output / f"{slides_only}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _create_pptx_file(tmp_output / f"{pptx_only}.pptx")
        _register_owner(tmp_output, slides_only)
        _register_owner(tmp_output, pptx_only)

        data = client.get("/api/v1/pptx/history/stats").json()

        assert data["total"] == 1
        assert data["completed"] == 0
        assert data["failed"] == 1
        assert data["completed"] <= data["total"]

    def test_stats_counts_running_separately(
        self, client, tmp_output, sample_outline, monkeypatch
    ):
        ppt_id = str(uuid.uuid4())
        with open(tmp_output / f"{ppt_id}_slides.json", "w") as f:
            json.dump(sample_outline["slides"], f)
        _register_owner(tmp_output, ppt_id)

        async def _statuses(_db, _task_ids, _user_id):
            return {
                ppt_id: {
                    "status": "running",
                    "error_message": None,
                    "progress": 40,
                    "progress_message": "正在渲染页面",
                }
            }

        monkeypatch.setattr(
            "app.api.v1.aiGeneratorPptx._load_ppt_task_statuses",
            _statuses,
        )

        data = client.get("/api/v1/pptx/history/stats").json()
        assert data["total"] == 1
        assert data["completed"] == 0
        assert data["failed"] == 0
        assert data["running"] == 1


# ===========================================================================
# 10. POST /api/v1/generate-text (仅大纲)
# ===========================================================================

class TestGenerateText:
    """大纲生成端点测试"""

    @staticmethod
    def _draft():
        from app.schema.ppt_outline import ContentBlock

        slide = SimpleNamespace(
            slide_type="key_points",
            title="概述",
            content_blocks=[ContentBlock(type="text", content="要点1")],
            asset_intent=None,
            speaker_notes="",
            narrative_role="opportunity_map",
        )
        return SimpleNamespace(
            id="outline-1",
            version=1,
            status="draft",
            title="AI 发展趋势",
            slides=[slide],
        )

    @patch("app.api.v1.aiGeneratorPptx.persist_create_ppt_outline", new_callable=AsyncMock)
    def test_generate_text_success(self, mock_persist, client):
        mock_persist.return_value = self._draft()

        resp = client.post("/api/v1/generate-text", json={
            "topic": "AI 发展趋势",
            "num_slides": 5,
        })
        assert resp.status_code == 200
        data = resp.json()
        assert data["title"] == "AI 发展趋势"
        assert "slides" in data
        assert data["total_slides"] > 0

    @patch("app.api.v1.aiGeneratorPptx.persist_create_ppt_outline", new_callable=AsyncMock)
    def test_generate_text_agent_failure(self, mock_persist, client):
        mock_persist.side_effect = RuntimeError("LLM 失败")

        resp = client.post("/api/v1/generate-text", json={
            "topic": "测试",
            "num_slides": 5,
        })
        assert resp.status_code == 500

    def test_generate_text_validation_error(self, client):
        """缺少必填字段 topic"""
        resp = client.post("/api/v1/generate-text", json={"num_slides": 5})
        assert resp.status_code == 422
