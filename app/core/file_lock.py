"""跨进程文件锁与原子 JSON 写入。

``asyncio.Lock`` 只在单进程内生效，多 worker 部署下无法阻止不同进程
同时读-改-写同一个 JSON 文件，导致计数丢失或文件被写坏。这里基于
``fcntl.flock`` 提供进程间互斥，配合临时文件 + ``os.replace`` 的原子写入，
让「读取当前值 -> 自增 -> 落盘」成为一个不可分割的操作。
"""

from __future__ import annotations

import json
import os
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path
from typing import Any

try:
    import fcntl
except ImportError:  # pragma: no cover - 非 Unix 平台退化为无锁
    fcntl = None


@contextmanager
def interprocess_lock(lock_path: Path) -> Iterator[None]:
    """获取跨进程排他锁；非 Unix 平台或无法加锁时退化为无锁执行。"""
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with open(lock_path, "a+", encoding="utf-8") as lock_file:
        if fcntl is None:
            yield
            return
        fcntl.flock(lock_file, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lock_file, fcntl.LOCK_UN)


def atomic_write_json(path: Path, data: Any) -> None:
    """先写唯一临时文件再原子重命名，避免读者看到半截 JSON。"""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{os.urandom(4).hex()}.tmp")
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass
