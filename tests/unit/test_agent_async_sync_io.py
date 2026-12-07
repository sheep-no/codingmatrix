"""`app/agent` 协程内不得直接执行同步磁盘 IO。

生成主链路曾在 async 函数里同步调用 ``Path.read_text`` / ``Path.write_text`` /
``open``，文件读写发生在事件循环线程。单机单 worker 下不明显，并发文件生成
或多用户编排时会叠加成事件循环停顿。此门禁静态扫描 ``app/agent``，要求这类
调用改走 ``asyncio.to_thread``。
"""

import ast
from pathlib import Path

import pytest

AGENT_ROOT = Path(__file__).resolve().parents[2] / "app" / "agent"
SYNC_IO_NAMES = frozenset({"read_text", "write_text", "read_bytes", "write_bytes", "open"})


def _iter_async_sync_io(path: Path):
    """遍历 async 函数体（不跨入嵌套函数），产出同步 IO 调用位置。"""
    tree = ast.parse(path.read_text(encoding="utf-8"))
    hits = []

    def walk(node: ast.AST, async_name: str) -> None:
        for child in ast.iter_child_nodes(node):
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                continue
            if isinstance(child, ast.Call):
                func = child.func
                name = (
                    func.attr
                    if isinstance(func, ast.Attribute)
                    else getattr(func, "id", "")
                )
                if name in SYNC_IO_NAMES:
                    hits.append((child.lineno, async_name, name))
            walk(child, async_name)

    for node in ast.walk(tree):
        if isinstance(node, ast.AsyncFunctionDef):
            walk(node, node.name)
    return hits


def test_agent_async_functions_do_not_call_sync_io():
    violations = []
    for path in sorted(AGENT_ROOT.rglob("*.py")):
        if "__pycache__" in path.parts:
            continue
        for lineno, async_name, name in _iter_async_sync_io(path):
            relative = path.relative_to(AGENT_ROOT.parent.parent)
            violations.append(f"{relative}:{lineno} async {async_name}() -> {name}")

    assert not violations, (
        "协程内禁止同步磁盘 IO，请改用 asyncio.to_thread：\n" + "\n".join(violations)
    )


@pytest.mark.parametrize(
    "source, expected",
    [
        (
            "async def f(p):\n    return p.read_text()\n",
            [(2, "f", "read_text")],
        ),
        (
            "async def f(p):\n    await asyncio.to_thread(p.read_text)\n",
            [],
        ),
        (
            "def f(p):\n    return p.read_text()\n",
            [],
        ),
        (
            "async def outer(p):\n    def inner():\n        return p.read_text()\n    return inner\n",
            [],
        ),
        (
            "async def f(p):\n    with open(p) as handle:\n        return handle.read()\n",
            [(2, "f", "open")],
        ),
    ],
)
def test_detector_matches_expected_shapes(tmp_path, source, expected):
    target = tmp_path / "sample.py"
    target.write_text(source, encoding="utf-8")

    assert _iter_async_sync_io(target) == expected
