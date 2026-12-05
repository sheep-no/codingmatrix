import signal
import subprocess

import pytest
from pptx import Presentation
from pptx.util import Inches


@pytest.mark.asyncio
async def test_pdf_export_converts_pptx_to_requested_path(tmp_path, monkeypatch):
    from app.api.v1 import aiGeneratorPptx

    pptx_path = tmp_path / "task.pptx"
    pdf_path = tmp_path / "task.pdf"
    pptx_path.write_bytes(b"pptx")

    def fake_run(command, _timeout):
        (tmp_path / "task.pdf").write_bytes(b"pdf")
        return type("Completed", (), {"returncode": 0, "stderr": ""})()

    # 固定 LibreOffice 探测结果，避免依赖宿主是否安装 LibreOffice。
    monkeypatch.setattr(
        "shutil.which",
        lambda name: "/usr/bin/libreoffice" if name in ("libreoffice", "soffice") else None,
    )
    monkeypatch.setattr(aiGeneratorPptx, "_run_libreoffice_command", fake_run)
    await aiGeneratorPptx._convert_pptx_to_pdf(pptx_path, pdf_path)
    assert pdf_path.read_bytes() == b"pdf"


@pytest.mark.asyncio
async def test_pdf_export_falls_back_without_libreoffice(tmp_path, monkeypatch):
    from app.api.v1 import aiGeneratorPptx

    pptx_path = tmp_path / "task.pptx"
    pdf_path = tmp_path / "task.pdf"
    pptx_path.write_bytes(b"pptx")

    monkeypatch.setattr("shutil.which", lambda _name: None)

    def fake_render(source, target):
        assert source == pptx_path
        target.write_bytes(b"fallback-pdf")

    monkeypatch.setattr(aiGeneratorPptx, "_render_pptx_fallback_pdf", fake_render)
    await aiGeneratorPptx._convert_pptx_to_pdf(pptx_path, pdf_path)
    assert pdf_path.read_bytes() == b"fallback-pdf"


def test_libreoffice_timeout_kills_process_group(monkeypatch):
    from app.api.v1 import aiGeneratorPptx

    killed = []

    class _HangingProcess:
        pid = 4242
        returncode = -15

        def __init__(self):
            self.alive = True

        def communicate(self, timeout=None):
            if self.alive:
                raise subprocess.TimeoutExpired(["libreoffice"], timeout)
            return "", ""

        def poll(self):
            return None if self.alive else self.returncode

        def wait(self, timeout=None):
            self.alive = False
            return self.returncode

        def terminate(self):
            self.alive = False

    monkeypatch.setattr(subprocess, "Popen", lambda *_a, **_k: _HangingProcess())
    monkeypatch.setattr(
        aiGeneratorPptx.os,
        "killpg",
        lambda pid, sig: killed.append((pid, sig)),
    )

    with pytest.raises(RuntimeError, match="超时"):
        aiGeneratorPptx._run_libreoffice_command(["libreoffice"], 1)

    assert (4242, signal.SIGTERM) in killed


def test_fallback_pdf_renders_slide_text(tmp_path):
    from app.api.v1 import aiGeneratorPptx

    pptx_path = tmp_path / "deck.pptx"
    presentation = Presentation()
    slide = presentation.slides.add_slide(presentation.slide_layouts[6])
    box = slide.shapes.add_textbox(Inches(1), Inches(1), Inches(6), Inches(2))
    box.text_frame.text = "季度复盘\n增长路径"
    presentation.save(pptx_path)

    pdf_path = tmp_path / "deck.pdf"
    aiGeneratorPptx._render_pptx_fallback_pdf(pptx_path, pdf_path)
    assert pdf_path.is_file()
    assert pdf_path.stat().st_size > 0
    assert pdf_path.read_bytes().startswith(b"%PDF")
