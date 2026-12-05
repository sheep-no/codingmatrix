"""
Code Execution Node - 代码执行节点

在当前主机执行 Python/JS 代码
"""

import ast
import asyncio
import json
import logging
import os
import signal
import tempfile
import textwrap
from typing import Any, Dict, List

from app.schema.workflow import TaskType
from app.utils.workflow.node_types.base import NodeResult, TaskNodeBase

logger = logging.getLogger(__name__)

# 单个进程流（stdout/stderr）保留的最大字节数，超出部分丢弃但继续读完
_MAX_OUTPUT_BYTES = 1_000_000

# 预置常用模块与符号：代码只用不 import 时自动补 import，避免 NameError。
_PRELUDE_MODULES = (
    "json",
    "os",
    "sys",
    "re",
    "math",
    "datetime",
    "pathlib",
    "collections",
    "itertools",
    "statistics",
    "csv",
    "time",
    "random",
)
_PRELUDE_SYMBOL_IMPORTS = {
    "Path": "from pathlib import Path",
    "defaultdict": "from collections import defaultdict",
    "Counter": "from collections import Counter",
    "deque": "from collections import deque",
    "timedelta": "from datetime import timedelta",
    "timezone": "from datetime import timezone",
}


class CodeExecutionNode(TaskNodeBase):
    """
    代码执行节点

    以子进程方式执行代码；不提供容器/沙箱隔离，进程拥有与后端服务相同的宿主机权限。
    仅应执行可信代码，执行 LLM 生成代码前需由上层做权限与内容管控。

    参数:
        code: 要执行的代码
        language: 语言 (python/javascript，默认 python)
        timeout: 超时时间（秒，默认 60）
    """

    task_type = TaskType.CODE_EXECUTION

    def __init__(self, node_id: str, params: Dict[str, Any]):
        super().__init__(node_id, params)

    def get_required_params(self) -> List[str]:
        return ["code"]

    def get_optional_params(self) -> Dict[str, Any]:
        return {
            "language": "python",
            "timeout": 60,
            "output_variable": "",
        }

    def validate_params(self) -> List[str]:
        errors = []

        if "code" not in self.params:
            errors.append("Missing required parameter: code")
        elif not isinstance(self.params["code"], str):
            errors.append("Parameter 'code' must be a string")
        elif len(self.params["code"].strip()) == 0:
            errors.append("Parameter 'code' cannot be empty")

        if "language" in self.params:
            lang = self.params["language"]
            if lang not in ("python", "javascript", "js"):
                errors.append("Parameter 'language' must be 'python' or 'javascript'")

        if "timeout" in self.params:
            if not isinstance(self.params["timeout"], (int, float)):
                errors.append("Parameter 'timeout' must be a number")
            elif self.params["timeout"] < 1 or self.params["timeout"] > 300:
                errors.append("Parameter 'timeout' must be between 1 and 300")

        return errors

    async def execute(self, context: Dict[str, Any]) -> NodeResult:
        """
        执行代码

        Args:
            context: 执行上下文

        Returns:
            NodeResult: 执行结果
        """
        raw_code = self.params["code"]
        language = self.params.get("language", "python")
        timeout = self.params.get("timeout", 60)
        output_variable = str(self.params.get("output_variable") or "").strip()

        try:
            logger.info(f"[{self.node_id}] 开始执行代码 | language={language}")

            if language == "python":
                code, syntax_error = self._prepare_python_code(raw_code)
                if syntax_error:
                    return NodeResult.error_result(
                        error=syntax_error,
                        metadata={
                            "node_type": self.task_type.value,
                            "language": language,
                            "syntax_error": True,
                        },
                    )
                code = self._normalize_code(code)
                result = await self._execute_python(code, timeout)
            elif language in ("javascript", "js"):
                result = await self._execute_javascript(raw_code, timeout)
            else:
                return NodeResult.error_result(
                    error=f"Unsupported language: {language}",
                    metadata={"node_type": self.task_type.value}
                )

            logger.info(f"[{self.node_id}] 代码执行完成 | exit_code={result['exit_code']}")

            if result["exit_code"] != 0:
                error_msg = f"Code execution failed with exit code {result['exit_code']}"
                if result["stderr"]:
                    error_msg += f": {result['stderr'].strip()}"
                return NodeResult.error_result(
                    error=error_msg,
                    metadata={
                        "node_type": self.task_type.value,
                        "language": language,
                        "exit_code": result["exit_code"],
                        "stdout": result["stdout"],
                        "stderr": result["stderr"],
                    }
                )

            data = {
                "stdout": result["stdout"],
                "stderr": result["stderr"],
                "exit_code": result["exit_code"],
                "language": language,
            }
            metadata = {
                "node_type": self.task_type.value,
                "language": language,
                "exit_code": result["exit_code"],
            }
            if output_variable:
                value = self._parse_stdout_value(result["stdout"])
                data["result"] = value
                data["output_variable"] = output_variable
                metadata["output_variable"] = output_variable
                metadata["output_variable_value"] = value

            return NodeResult.success_result(data=data, metadata=metadata)

        except asyncio.TimeoutError:
            error_msg = f"Code execution timeout after {timeout} seconds"
            logger.error(f"[{self.node_id}] {error_msg}")
            return NodeResult.error_result(
                error=error_msg,
                metadata={"node_type": self.task_type.value, "timeout": timeout}
            )
        except Exception as e:
            error_msg = f"Code execution failed: {str(e)}"
            logger.error(f"[{self.node_id}] {error_msg}")
            return NodeResult.error_result(
                error=error_msg,
                metadata={"node_type": self.task_type.value}
            )

    async def _execute_python(self, code: str, timeout: int) -> Dict[str, Any]:
        """执行 Python 代码"""
        with tempfile.NamedTemporaryFile(
            mode='w',
            suffix='.py',
            delete=False
        ) as f:
            f.write(code)
            temp_file = f.name

        try:
            return await self._run_command(['python3', temp_file], timeout)
        finally:
            os.unlink(temp_file)

    @classmethod
    def _prepare_python_code(cls, code: str) -> tuple[str, str | None]:
        """语法检查并按需补 import，返回 (可执行代码, 错误信息)。"""
        try:
            tree = ast.parse(code)
        except SyntaxError as e:
            line = e.lineno or 0
            column = e.offset or 0
            return code, f"Python 语法错误（第 {line} 行第 {column} 列）：{e.msg}"

        used = {
            node.id
            for node in ast.walk(tree)
            if isinstance(node, ast.Name) and isinstance(node.ctx, ast.Load)
        }
        imports = [
            f"import {module}"
            for module in _PRELUDE_MODULES
            if module in used
        ]
        imports.extend(
            statement
            for symbol, statement in _PRELUDE_SYMBOL_IMPORTS.items()
            if symbol in used
        )
        if not imports:
            return code, None

        lines = code.splitlines(keepends=True)
        insert_at = 0
        for index, line in enumerate(lines):
            stripped = line.strip()
            if stripped.startswith("from __future__ import"):
                insert_at = index + 1
            elif stripped and not stripped.startswith("#"):
                break
        prefix = "".join(lines[:insert_at])
        suffix = "".join(lines[insert_at:])
        if prefix and not prefix.endswith("\n"):
            prefix += "\n"
        return prefix + "\n".join(imports) + "\n" + suffix, None

    @staticmethod
    def _normalize_code(code: str) -> str:
        """允许模型把脚本写成函数体：顶层 return 自动包进 main 并输出结果。"""
        try:
            tree = ast.parse(code)
        except SyntaxError:
            return code
        if not any(isinstance(node, ast.Return) for node in tree.body):
            return code

        body = textwrap.indent(code, "    ")
        return (
            "import json as __workflow_json\n"
            "def __workflow_main__():\n"
            f"{body}\n"
            "    return None\n"
            "__workflow_result__ = __workflow_main__()\n"
            "if __workflow_result__ is not None:\n"
            "    print(__workflow_json.dumps("
            "__workflow_result__, ensure_ascii=False, default=str))\n"
        )

    @staticmethod
    def _parse_stdout_value(stdout: str) -> Any:
        """把脚本 stdout 的 JSON 结果还原为结构化值，普通文本原样返回。"""
        text = (stdout or "").strip()
        if not text:
            return None
        try:
            return json.loads(text)
        except (TypeError, ValueError):
            return stdout.rstrip("\n")

    async def _execute_javascript(self, code: str, timeout: int) -> Dict[str, Any]:
        """执行 JavaScript 代码"""
        with tempfile.NamedTemporaryFile(
            mode='w',
            suffix='.js',
            delete=False
        ) as f:
            f.write(code)
            temp_file = f.name

        try:
            return await self._run_command(['node', temp_file], timeout)
        finally:
            os.unlink(temp_file)

    async def _run_command(self, command: List[str], timeout: int) -> Dict[str, Any]:
        """运行子进程并收集有上限的输出。

        子进程放入独立进程组：超时后杀掉整个进程组，避免脚本派生的孙进程逃逸；
        输出超过 _MAX_OUTPUT_BYTES 时只保留前若干字节，但继续读到 EOF，
        防止管道写满导致子进程阻塞。
        """
        process = await asyncio.create_subprocess_exec(
            *command,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            start_new_session=True,
        )

        try:
            stdout, stderr, _ = await asyncio.wait_for(
                asyncio.gather(
                    self._read_limited(process.stdout, _MAX_OUTPUT_BYTES),
                    self._read_limited(process.stderr, _MAX_OUTPUT_BYTES),
                    process.wait(),
                ),
                timeout=timeout,
            )
        except asyncio.TimeoutError:
            try:
                os.killpg(os.getpgid(process.pid), signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                process.kill()
            await process.wait()
            raise

        return {
            "stdout": stdout.decode('utf-8', errors='replace'),
            "stderr": stderr.decode('utf-8', errors='replace'),
            "exit_code": process.returncode,
        }

    @staticmethod
    async def _read_limited(stream, limit: int) -> bytes:
        """读取流直至 EOF，仅保留前 limit 字节。"""
        if stream is None:
            return b""

        chunks: List[bytes] = []
        size = 0
        while True:
            chunk = await stream.read(8192)
            if not chunk:
                break
            if size < limit:
                keep = chunk[: limit - size]
                chunks.append(keep)
                size += len(keep)

        return b"".join(chunks)
