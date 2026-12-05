"""PPT preview must not allow inline slide data to break out of <script>."""

import json

from app.api.v1 import aiGeneratorPptx as pptx


def test_preview_escapes_script_breakout(tmp_path, monkeypatch):
    monkeypatch.setattr(pptx, "PPT_OUTPUT_DIR", tmp_path)
    ppt_id = "12345678-1234-1234-1234-123456789abc"
    payload = {
        "slides": [
            {
                "title": "</script><img src=x onerror=alert(1)>",
                "content": "正常内容",
            }
        ]
    }
    (tmp_path / f"{ppt_id}_slides.json").write_text(
        json.dumps(payload, ensure_ascii=False), encoding="utf-8"
    )

    html = pptx.generate_preview_html(ppt_id)

    assert "</script><img" not in html
    assert "\\u003c/script" in html
