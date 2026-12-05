"""
安全代码执行器 - AICloud 代码执行沙箱

支持 Python, Node.js, Go 代码的安全执行。
使用 subprocess 隔离并限制 CPU、内存与运行时间，静态拦截网络与系统调用。

说明：本模块只做进程级约束与静态拦截，不等同于内核级隔离。
"""

import ast
import asyncio
import logging
import os
import re
import signal
import tempfile
import time
import uuid
from dataclasses import dataclass
from typing import Dict, List, Optional

logger = logging.getLogger(__name__)


@dataclass
class CodeExecutionResult:
    """代码执行结果"""
    success: bool
    output: str
    error: str
    exit_code: int
    execution_time: float
    language: str


# 严格禁止的系统调用和模块
BANNED_PYTHON_MODULES = {
    "os", "sys", "subprocess", "multiprocessing", "socket",
    "http", "urllib", "requests", "ftplib", "smtplib",
    "pickle", "shelve", "ctypes", "importlib",
    # 文件系统与本地资源访问
    "pathlib", "io", "shutil", "tempfile", "glob", "mmap",
    "pty", "dbm", "sqlite3", "webbrowser",
}

# Go 侧禁用导入包。仅禁 net/os/exec/syscall/unsafe 会漏掉 `import "os"`——
# os.ReadFile/os.WriteFile/os.Remove 可任意读写宿主文件，io/ioutil 同理。
GO_BANNED_IMPORTS = {
    "os", "os/exec", "os/user", "os/signal",
    "io/ioutil",
    "net", "net/http", "net/rpc",
    "syscall", "unsafe", "plugin", "runtime/cgo",
    # cgo 伪包：import "C" 可直接执行任意 C 代码
    "C",
}


# Python 沙箱逃逸链普遍经 dunder 属性找回任意对象：`().__class__.__bases__[0]
# .__subclasses__()` 可枚举出 `subprocess.Popen` 等；函数对象的 `__globals__`
# 可拿到模块全局。这里拦截逃逸专用属性名，属对黑名单的纵深防御，不追求完备
# （彻底隔离需 OS 级沙箱）。常见的 `__init__`/`__str__`/`__class__` 等正常
# dunder 不在其中，避免误伤常规代码。
DANGEROUS_PYTHON_ATTRS = {
    "__subclasses__", "__globals__", "__bases__", "__mro__",
    "__reduce__", "__reduce_ex__", "__getattribute__",
    "__code__", "__closure__", "__loader__", "__spec__",
    "__self__", "__func__", "__import__",
}


def _find_banned_go_import(code: str) -> Optional[str]:
    """
    返回代码中首个被禁的 Go 导入包名，未命中返回 None。

    只解析 import 声明里的字符串字面量，兼容单行 `import "pkg"`、
    带别名 `import _ "pkg"` 与多行 `import ( ... )` 三种写法；
    普通字符串字面量中的同名文本不会误判。
    """
    # Go 的导入路径可用解释字符串（"pkg"）或原始字符串（`pkg`），两者都要覆盖。
    candidates: List[str] = []
    for block in re.finditer(r"import\s*\(([^)]*)\)", code, re.DOTALL):
        candidates.extend(re.findall(r'["`]([^"`\n]+)["`]', block.group(1)))
    for match in re.finditer(r'import\s+(?:[\w.]+\s+)?["`]([^"`\n]+)["`]', code):
        candidates.append(match.group(1))

    for pkg in candidates:
        if pkg in GO_BANNED_IMPORTS:
            return pkg
    return None


# JavaScript 侧禁止的语法/全局对象。子串检查可被空格、大小写与动态拼接绕过，
# 因此统一用忽略大小写的正则匹配关键标识符。
JS_FORBIDDEN_PATTERNS = [
    (r"\brequire\s*\(", "禁止使用 require"),
    (r"\bimport\s*\(", "禁止使用动态 import"),
    (r"\bprocess\b", "禁止访问 process"),
    (r"\bglobalThis\b", "禁止访问 globalThis"),
    (r"\bfetch\s*\(", "禁止使用 fetch"),
    (r"\bXMLHttpRequest\b", "禁止使用 XMLHttpRequest"),
    (r"\bWebSocket\b", "禁止使用 WebSocket"),
    (r"\bchild_process\b", "禁止使用 child_process"),
]

COMPILED_JS_FORBIDDEN = [
    (re.compile(pattern, re.IGNORECASE), message)
    for pattern, message in JS_FORBIDDEN_PATTERNS
]


class CodeExecutor:
    """安全代码执行器"""

    MAX_EXECUTION_TIME = 10  # 最大执行时间（秒）
    MAX_OUTPUT_SIZE = 10240  # 最大输出大小（10KB）
    MAX_MEMORY_MB = 256  # 最大内存限制（MB）

    def __init__(self, workspace_path: Optional[str] = None):
        if workspace_path is None:
            # 缺省时不落裸 /tmp（AE2）：用独立子目录，避免与宿主临时文件混放
            workspace_path = os.path.join(tempfile.gettempdir(), "aicloud_sandbox")
            os.makedirs(workspace_path, exist_ok=True)
        self.workspace_path = workspace_path

    def _sandbox_dirs(self) -> Dict[str, str]:
        """
        返回沙箱子进程的 HOME / WORK_DIR。

        `ContextIsolator.setup_sandbox` 声明的沙箱环境此前从未落到任何子进程
        （CI1），这里按 workspace 根推导并注入，使家目录固定在工作目录的
        父目录，避免子进程读写宿主 HOME。
        """
        workspace = os.path.abspath(self.workspace_path)
        sandbox_home = os.path.dirname(workspace)
        if sandbox_home in ("", os.sep):
            sandbox_home = workspace
        return {"HOME": sandbox_home, "WORK_DIR": workspace}

    @staticmethod
    def _normalize_error(stderr: str, returncode: int, timeout: int) -> str:
        """RLIMIT_CPU 会在 wait_for 超时前用信号杀死进程，此时 stderr 为空。"""
        if not stderr.strip() and returncode in (-signal.SIGKILL, -signal.SIGXCPU):
            return f"执行超时（超过 {timeout} 秒）"
        return stderr

    def _sanitize_error(self, text: str, replacements: Optional[Dict[str, str]] = None) -> str:
        """隐藏服务器沙箱绝对路径，保留可读的 traceback 行号。"""
        if not text:
            return text
        paths = {self.workspace_path: "<sandbox>"}
        paths.update(replacements or {})
        cleaned = text
        for raw, label in sorted(paths.items(), key=lambda item: len(item[0]), reverse=True):
            if raw:
                cleaned = cleaned.replace(raw, label)
        cleaned = re.sub(r"/sandbox/\d+(?:/workspace)?", "<sandbox>", cleaned)
        cleaned = re.sub(r"exec_[0-9a-f]{8}(\.(?:py|js|go))?", r"main\1", cleaned)
        return cleaned

    @staticmethod
    def _child_limits(cpu_seconds: int, limit_address_space: bool = False):
        """
        生成 preexec_fn，在子进程 exec 前设置资源上限。

        Args:
            cpu_seconds: CPU 时间上限（秒）
            limit_address_space: 是否限制虚拟地址空间（仅 Python 解释器安全，
                Node/Go 运行时会预留大量虚拟内存，限制后会无法启动）
        """
        cpu = max(1, int(cpu_seconds))
        memory_bytes = CodeExecutor.MAX_MEMORY_MB * 1024 * 1024

        def _apply() -> None:
            try:
                import resource

                resource.setrlimit(resource.RLIMIT_CPU, (cpu, cpu))
                if limit_address_space:
                    resource.setrlimit(
                        resource.RLIMIT_AS, (memory_bytes, memory_bytes)
                    )
            except Exception:
                # 资源限制为 best-effort，缺少 resource 或不支持时不影响执行
                pass

        return _apply

    async def execute(
        self,
        code: str,
        language: str,
        timeout: int = MAX_EXECUTION_TIME
    ) -> CodeExecutionResult:
        """
        执行代码片段

        Args:
            code: 代码内容
            language: 语言类型 (python, javascript, go)
            timeout: 超时时间（秒）

        Returns:
            CodeExecutionResult
        """
        lang = language.lower().strip()
        if lang in ("python", "py"):
            return await self._execute_python(code, timeout)
        elif lang in ("javascript", "js", "node"):
            return await self._execute_javascript(code, timeout)
        elif lang in ("go", "golang"):
            return await self._execute_go(code, timeout)
        else:
            return CodeExecutionResult(
                success=False,
                output="",
                error=f"不支持的语言: {language}",
                exit_code=-1,
                execution_time=0.0,
                language=language
            )

    async def _execute_python(self, code: str, timeout: int) -> CodeExecutionResult:
        """执行 Python 代码"""
        import ast
        import time

        start_time = time.time()

        # 语法检查与AST分析
        try:
            tree = ast.parse(code)
            self._check_python_ast(tree)
        except SyntaxError as e:
            return CodeExecutionResult(
                success=False, output="", error=f"语法错误: {e}",
                exit_code=1, execution_time=0.0, language="python"
            )
        except ValueError as e:
            return CodeExecutionResult(
                success=False, output="", error=str(e),
                exit_code=1, execution_time=0.0, language="python"
            )

        # 写入临时文件
        file_name = f"exec_{uuid.uuid4().hex[:8]}.py"
        file_path = os.path.join(self.workspace_path, file_name)

        try:
            with open(file_path, "w", encoding="utf-8") as f:
                f.write(code)

            # 使用受限环境执行
            proc = await asyncio.create_subprocess_exec(
                "python3",
                "-u", file_path,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env={
                    "PATH": "/usr/local/bin:/usr/bin:/bin",
                    **self._sandbox_dirs(),
                    "PYTHONUNBUFFERED": "1",
                    "PYTHONDONTWRITEBYTECODE": "1",
                    "LANG": os.environ.get("LANG", "en_US.UTF-8"),
                },
                cwd=self.workspace_path,
                preexec_fn=self._child_limits(timeout, limit_address_space=True),
            )

            try:
                stdout, stderr = await asyncio.wait_for(
                    proc.communicate(), timeout=timeout
                )
                out = stdout.decode("utf-8", errors="replace")
                err = stderr.decode("utf-8", errors="replace")
                success = proc.returncode == 0
            except asyncio.TimeoutError:
                proc.kill()
                await proc.communicate()
                out = ""
                err = f"执行超时（超过 {timeout} 秒）"
                success = False

            exec_time = time.time() - start_time
            err = self._normalize_error(err, proc.returncode, timeout)
            err = self._sanitize_error(err, {file_path: "<sandbox>/main.py"})
            return CodeExecutionResult(
                success=success,
                output=self._truncate_output(out),
                error=self._truncate_output(err),
                exit_code=proc.returncode if success else -1,
                execution_time=exec_time,
                language="python"
            )
        finally:
            if os.path.exists(file_path):
                os.remove(file_path)

    def _check_python_ast(self, tree: ast.AST):
        """检查 Python AST 以禁止危险操作"""
        banned_calls = {"exec", "eval", "compile", "open", "__import__", "getattr", "setattr", "delattr", "globals", "locals", "vars"}
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    if alias.name.split(".")[0] in BANNED_PYTHON_MODULES:
                        raise ValueError(f"禁止导入模块: {alias.name}")
            elif isinstance(node, ast.ImportFrom):
                if node.module and node.module.split(".")[0] in BANNED_PYTHON_MODULES:
                    raise ValueError(f"禁止导入模块: {node.module}")
            elif isinstance(node, ast.Name):
                if node.id == "__builtins__":
                    raise ValueError("禁止访问 __builtins__")
            elif isinstance(node, ast.Attribute):
                if node.attr in DANGEROUS_PYTHON_ATTRS:
                    raise ValueError(f"禁止访问属性: {node.attr}")
            elif isinstance(node, ast.Call):
                if isinstance(node.func, ast.Name) and node.func.id in banned_calls:
                    raise ValueError(f"禁止调用函数: {node.func.id}")
                if isinstance(node.func, ast.Attribute):
                    if node.func.attr in ("system", "popen"):
                        raise ValueError(f"禁止调用方法: {node.func.attr}")

    async def _execute_javascript(self, code: str, timeout: int) -> CodeExecutionResult:
        """执行 JavaScript/Node.js 代码"""
        start_time = time.time()

        # 静态拦截 require/process/fetch 等逃逸与出网入口，避免依赖易绕过的子串匹配
        for pattern, message in COMPILED_JS_FORBIDDEN:
            if pattern.search(code):
                return CodeExecutionResult(
                    success=False, output="", error=message,
                    exit_code=1, execution_time=0.0, language="javascript"
                )

        file_name = f"exec_{uuid.uuid4().hex[:8]}.js"
        file_path = os.path.join(self.workspace_path, file_name)

        try:
            with open(file_path, "w", encoding="utf-8") as f:
                f.write(code)

            proc = await asyncio.create_subprocess_exec(
                "node",
                f"--max-old-space-size={self.MAX_MEMORY_MB}",
                file_path,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                cwd=self.workspace_path,
                env={**os.environ, **self._sandbox_dirs()},
                preexec_fn=self._child_limits(timeout),
            )

            try:
                stdout, stderr = await asyncio.wait_for(
                    proc.communicate(), timeout=timeout
                )
                out = stdout.decode("utf-8", errors="replace")
                err = stderr.decode("utf-8", errors="replace")
                success = proc.returncode == 0
            except asyncio.TimeoutError:
                proc.kill()
                await proc.communicate()
                out = ""
                err = f"执行超时（超过 {timeout} 秒）"
                success = False

            exec_time = time.time() - start_time
            err = self._normalize_error(err, proc.returncode, timeout)
            err = self._sanitize_error(err, {file_path: "<sandbox>/main.js"})
            return CodeExecutionResult(
                success=success,
                output=self._truncate_output(out),
                error=self._truncate_output(err),
                exit_code=proc.returncode if success else -1,
                execution_time=exec_time,
                language="javascript"
            )
        finally:
            if os.path.exists(file_path):
                os.remove(file_path)

    async def _execute_go(self, code: str, timeout: int) -> CodeExecutionResult:
        """执行 Go 代码"""
        start_time = time.time()

        # 检查 package 和危险导入
        if "package main" not in code:
            code = "package main\n" + code
        if "func main()" not in code:
            return CodeExecutionResult(
                success=False, output="", error="缺少 func main() 入口函数",
                exit_code=1, execution_time=0.0, language="go"
            )

        banned_import = _find_banned_go_import(code)
        if banned_import:
            return CodeExecutionResult(
                success=False, output="", error=f"禁止导入包: {banned_import}",
                exit_code=1, execution_time=0.0, language="go"
            )

        file_name = f"exec_{uuid.uuid4().hex[:8]}"
        file_path = os.path.join(self.workspace_path, f"{file_name}.go")
        bin_path = os.path.join(self.workspace_path, file_name)

        try:
            with open(file_path, "w", encoding="utf-8") as f:
                f.write(code)

            # 编译
            compile_proc = await asyncio.create_subprocess_exec(
                "go", "build", "-o", bin_path, file_path,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                cwd=self.workspace_path,
                preexec_fn=self._child_limits(timeout),
            )
            try:
                _, compile_err = await asyncio.wait_for(
                    compile_proc.communicate(), timeout=timeout
                )
            except asyncio.TimeoutError:
                compile_proc.kill()
                await compile_proc.communicate()
                return CodeExecutionResult(
                    success=False,
                    output="",
                    error=f"执行超时（超过 {timeout} 秒）",
                    exit_code=-1,
                    execution_time=time.time() - start_time,
                    language="go"
                )
            if compile_proc.returncode != 0:
                return CodeExecutionResult(
                    success=False, output="",
                    error=self._sanitize_error(
                        compile_err.decode("utf-8", errors="replace"),
                        {
                            file_path: "<sandbox>/main.go",
                            bin_path: "<sandbox>/main",
                        },
                    ),
                    exit_code=compile_proc.returncode,
                    execution_time=time.time() - start_time,
                    language="go"
                )

            # 运行
            run_proc = await asyncio.create_subprocess_exec(
                bin_path,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                cwd=self.workspace_path,
                env={
                    **os.environ,
                    **self._sandbox_dirs(),
                    "GOMEMLIMIT": f"{self.MAX_MEMORY_MB}MiB",
                },
                preexec_fn=self._child_limits(timeout),
            )
            try:
                stdout, stderr = await asyncio.wait_for(
                    run_proc.communicate(), timeout=timeout
                )
                out = stdout.decode("utf-8", errors="replace")
                err = stderr.decode("utf-8", errors="replace")
                success = run_proc.returncode == 0
            except asyncio.TimeoutError:
                run_proc.kill()
                await run_proc.communicate()
                out = ""
                err = f"执行超时（超过 {timeout} 秒）"
                success = False

            exec_time = time.time() - start_time
            err = self._normalize_error(err, run_proc.returncode, timeout)
            err = self._sanitize_error(err, {file_path: "<sandbox>/main.go"})
            return CodeExecutionResult(
                success=success,
                output=self._truncate_output(out),
                error=self._truncate_output(err),
                exit_code=run_proc.returncode if success else -1,
                execution_time=exec_time,
                language="go"
            )
        finally:
            for f in [file_path, bin_path]:
                if os.path.exists(f):
                    os.remove(f)

    def _truncate_output(self, text: str) -> str:
        """截断过长的输出"""
        if len(text) > self.MAX_OUTPUT_SIZE:
            return text[:self.MAX_OUTPUT_SIZE] + "\n... (输出已截断)"
        return text
