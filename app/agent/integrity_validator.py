"""
IntegrityValidator - 完整性验证器

核心理念：在所有文件生成后，检查跨文件引用一致性。
确保所有被引用的模块都存在，所有导入路径都正确。

工作流程：
1. 提取每个文件的导入语句
2. 验证导入的模块是否在生成的文件中
3. 检查包的入口文件是否存在（支持多语言）
4. 验证前端与后端的 API 契约一致性
"""

import ast
import logging
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import ClassVar

logger = logging.getLogger(__name__)


@dataclass
class IntegrityIssue:
    """完整性问题"""
    file_path: str
    issue_type: str  # missing_module, missing_init, import_error, api_mismatch
    message: str
    severity: str = "error"  # error, warning
    suggestion: str | None = None


@dataclass
class IntegrityResult:
    """完整性验证结果"""
    passed: bool = True
    issues: list[IntegrityIssue] = field(default_factory=list)
    missing_files: list[str] = field(default_factory=list)
    fixed_files: list[str] = field(default_factory=list)

    def add_issue(self, issue: IntegrityIssue):
        self.issues.append(issue)
        if issue.severity == "error":
            self.passed = False

    @property
    def error_count(self) -> int:
        return len([i for i in self.issues if i.severity == "error"])

    @property
    def warning_count(self) -> int:
        return len([i for i in self.issues if i.severity == "warning"])


class IntegrityValidator:
    """
    完整性验证器 - 检查跨文件引用一致性

    验证内容：
    1. 导入验证：所有导入的模块都存在
    2. 包完整性：Python 包有 __init__.py（JS/TS 无目录级入口要求）
    3. 导入路径：导入路径与实际文件路径匹配
    4. API 契约：前端请求与后端响应一致（可选）
    """

    # Python 内置模块（不需要项目内文件）
    PYTHON_BUILTINS: ClassVar[set] = {
        'os', 'sys', 'json', 're', 'time', 'datetime', 'logging',
        'typing', 'pathlib', 'collections', 'asyncio', 'functools',
        'itertools', 'abc', 'copy', 'hashlib', 'hmac', 'secrets',
        'uuid', 'math', 'random', 'string', 'io', 'contextlib',
        'dataclasses', 'enum', 'struct', 'pickle', 'shelve', 'dbm',
        'sqlite3', 'csv', 'configparser', 'argparse', 'unittest',
        'threading', 'multiprocessing', 'subprocess', 'signal',
        'socket', 'ssl', 'http', 'urllib', 'email', 'html', 'xml',
        'base64', 'binascii', 'codecs', 'locale', 'gettext',
        'platform', 'ctypes', 'concurrent', 'queue', 'array',
        'weakref', 'types', 'operator', 'dis', 'ast', 'token',
        'keyword', 'tokenize', 'inspect', 'site', 'traceback',
        'linecache', 'warnings', 'importlib', 'pkgutil', 'modulefinder',
        'runpy', 'py_compile', 'compileall', 'zipfile', 'tarfile',
        'gzip', 'bz2', 'lzma', 'zlib', 'shutil', 'glob', 'fnmatch',
        'tempfile', 'filecmp', 'stat', 'fileinput', 'calendar',
        'pprint', 'textwrap', 'difflib', 'unicodedata', 'stringprep',
        'readline', 'rlcompleter',
    }

    # 常见第三方库（不需要项目内文件）
    COMMON_THIRD_PARTY: ClassVar[set] = {
        'fastapi', 'flask', 'django', 'sqlalchemy', 'pydantic',
        'uvicorn', 'gunicorn', 'requests', 'httpx', 'aiohttp',
        'numpy', 'pandas', 'scipy', 'matplotlib', 'sklearn',
        'torch', 'tensorflow', 'pytest', 'unittest', 'celery',
        'redis', 'pymongo', 'psycopg2', 'mysql', 'sqlite3',
        'jwt', 'jose', 'passlib', 'bcrypt', 'cryptography',
        'multipart', 'starlette', 'orjson', 'ujson',
        'alembic', 'tortoise', 'peewee', 'sqlmodel',
    }

    def __init__(self, project_type: str = "python", language_adapter=None):
        self.project_type = project_type
        self.language_adapter = language_adapter

    def validate(self, generated_files: dict[str, str]) -> IntegrityResult:
        """
        验证生成文件的完整性

        Args:
            generated_files: {文件路径: 文件内容}

        Returns:
            IntegrityResult 验证结果
        """
        result = IntegrityResult()

        # 0. 未显式传入适配器时按项目语言自动推断（仅一次，避免在校验中途
        #    改写 self.language_adapter 造成状态残留——混合项目里前端 JS 文件
        #    曾把后端校验整体切到 JavaScript）。
        self._ensure_language_adapter(generated_files)

        # 1. 检查包的入口文件
        self._check_package_init(generated_files, result)

        # 2. 提取并验证所有导入
        self._validate_imports(generated_files, result)

        # 3. 检查前端与后端 API 契约（如果有前端文件）
        frontend_extensions = {'.html', '.js', '.vue', '.jsx', '.tsx', '.ts', '.svelte', '.css'}
        backend_extensions = self.language_adapter.extensions if self.language_adapter else {'.py'}
        has_frontend = any(Path(f).suffix in frontend_extensions for f in generated_files)
        has_backend = any(Path(f).suffix in backend_extensions for f in generated_files)
        if has_frontend and has_backend:
            self._validate_api_contracts(generated_files, result)

        return result

    def _ensure_language_adapter(self, files: dict[str, str]) -> None:
        """未传入适配器时，按项目文件扩展名推断语言适配器。后端语言优先。

        - 仅在后端语言（python/go/java）中择一：混合前后端项目里不能因为
          存在前端 `.js` 文件就把后端导入校验与 API 提取整体切到 JavaScript。
        - 纯前端项目（无后端语言文件）才回退到 JavaScript 适配器。
        """
        if self.language_adapter:
            return
        from app.agent.adapters.language_adapter import LanguageAdapterRegistry

        extensions = {Path(f).suffix for f in files}
        for lang, exts in (
            ("python", {".py"}),
            ("go", {".go"}),
            ("java", {".java"}),
        ):
            if extensions & exts:
                adapter = LanguageAdapterRegistry.get_adapter(lang)
                if adapter:
                    self.language_adapter = adapter
                    return
        if extensions & {".js", ".jsx", ".ts", ".tsx"}:
            self.language_adapter = LanguageAdapterRegistry.get_adapter("javascript")

    def _check_package_init(self, files: dict[str, str], result: IntegrityResult):
        """检查包的入口文件是否存在（支持多语言）"""
        packages = set()

        # 适配器已在 validate 入口统一推断，这里不再改写 self.language_adapter
        adapter = self.language_adapter

        # 提取所有包路径
        for file_path in files:
            if '/' in file_path:
                parts = Path(file_path).parts
                # 检查每一级目录是否是包
                for i in range(1, len(parts)):
                    pkg_path = '/'.join(parts[:i])
                    if pkg_path and pkg_path not in packages:
                        packages.add(pkg_path)

        # 检查每个包是否有入口文件
        for pkg in packages:
            if adapter:
                missing = adapter.validate_package_structure(pkg, files)
                for init_path in missing:
                    if init_path not in files:
                        result.add_issue(IntegrityIssue(
                            file_path=pkg,
                            issue_type="missing_init",
                            message=f"包缺少入口文件: {pkg}",
                            severity="error",
                            suggestion=f"创建 {init_path}"
                        ))
                        result.missing_files.append(init_path)
            else:
                # Fallback: 使用通用包结构检查。
                # 无适配器时按项目文件扩展名推断入口文件名，避免对 Python 项目
                # 硬编码 index.js 造成假阳性与错误语言的补缺文件。
                extensions = {Path(f).suffix for f in files}
                if '.py' in extensions:
                    init_file = "__init__.py"
                elif extensions & {'.ts', '.tsx'}:
                    init_file = "index.ts"
                elif extensions & {'.js', '.jsx'}:
                    init_file = "index.js"
                else:
                    # 无可靠通用入口约定（如 Go/Java），跳过该包
                    continue
                init_path = f"{pkg}/{init_file}"
                if init_path not in files:
                    result.add_issue(IntegrityIssue(
                        file_path=pkg,
                        issue_type="missing_init",
                        message=f"包缺少入口文件: {pkg}",
                        severity="error",
                        suggestion=f"创建 {init_path}"
                    ))
                    result.missing_files.append(init_path)

    def _validate_imports(self, files: dict[str, str], result: IntegrityResult):
        """验证所有导入语句"""
        for file_path, content in files.items():
            # 使用语言适配器
            if self.language_adapter:
                imports = self.language_adapter.parse_imports(content, file_path)

                for imp in imports:
                    # 跳过相对导入和第三方库
                    if imp.is_relative or not self.language_adapter.is_project_module(imp.module):
                        continue

                    # 检查导入的模块是否存在
                    candidates = self.language_adapter.resolve_import_to_file(imp, file_path)
                    exists = any(c in files for c in candidates)

                    if not exists:
                        result.add_issue(IntegrityIssue(
                            file_path=file_path,
                            issue_type="missing_module",
                            message=f"导入的模块不存在: {imp.module}",
                            severity="error",
                            suggestion=f"确保 {imp.module} 在 file_plan 中有对应文件"
                        ))
            else:
                # Fallback: 通用导入检查
                extensions = {'.py'}
                file_ext = Path(file_path).suffix
                if file_ext not in extensions:
                    continue

                imports = self._extract_imports(content)

                for imp in imports:
                    # 跳过内置模块和第三方库
                    if self._is_builtin_or_third_party(imp):
                        continue

                    # 检查导入的模块是否存在
                    if not self._module_exists(imp, files):
                        result.add_issue(IntegrityIssue(
                            file_path=file_path,
                            issue_type="missing_module",
                            message=f"导入的模块不存在: {imp}",
                            severity="error",
                            suggestion=f"确保 {imp} 在 file_plan 中有对应文件"
                        ))

    def _extract_imports(self, content: str) -> list[str]:
        """提取 Python 文件中的所有导入"""
        imports = []

        # 匹配 import xxx 和 from xxx import yyy
        import_patterns = [
            r'^import\s+([\w.]+)',  # import xxx
            r'^from\s+([\w.]+)\s+import',  # from xxx import yyy
        ]

        for line in content.split('\n'):
            line = line.strip()
            if line.startswith('#'):
                continue

            for pattern in import_patterns:
                match = re.match(pattern, line)
                if match:
                    module = match.group(1)
                    # 只处理 app. 开头的项目内模块
                    if module.startswith(('app', 'src')):
                        imports.append(module)

        return imports

    def _is_builtin_or_third_party(self, module: str) -> bool:
        """判断是否是内置模块或第三方库"""
        # 获取顶级模块名
        top_level = module.split('.')[0]

        if top_level in self.PYTHON_BUILTINS:
            return True
        if top_level in self.COMMON_THIRD_PARTY:
            return True
        # 相对导入
        return bool(module.startswith('.'))

    def _module_exists(self, module: str, files: dict[str, str]) -> bool:
        """检查模块是否在生成的文件中存在"""
        # 使用语言适配器
        if self.language_adapter:
            from app.agent.adapters.language_adapter import ImportInfo
            imp = ImportInfo(module=module, is_relative=False)
            candidates = self.language_adapter.resolve_import_to_file(imp, "")
            return any(c in files for c in candidates)

        # Fallback: 通用检查（无适配器时只有 Python 约定可判定）
        extensions = {'.py'}
        pkg_path = module.replace('.', '/')

        # 检查各种可能的文件路径
        for ext in extensions:
            file_path = f"{pkg_path}{ext}"
            if file_path in files:
                return True

        # 检查是否是包内的模块
        for f in files:
            if f.startswith(pkg_path + '/'):
                return True

        return False

    def _validate_api_contracts(self, files: dict[str, str], result: IntegrityResult):
        """验证前端与后端的 API 契约一致性"""
        # 提取后端 API 端点和响应模型
        backend_apis = self._extract_backend_apis(files)
        # 提取前端 API 调用
        frontend_calls = self._extract_frontend_api_calls(files)

        # 检查前端调用的 API 是否存在
        for call in frontend_calls:
            endpoint = call['endpoint']
            method = call['method']
            file_path = call['file']

            # 检查端点是否存在（method + path 二元组）
            if not self._api_endpoint_exists(endpoint, method, backend_apis):
                result.add_issue(IntegrityIssue(
                    file_path=file_path,
                    issue_type="api_mismatch",
                    message=f"前端调用的 API 端点可能不存在: {method} {endpoint}",
                    severity="warning",
                    suggestion=f"确保后端有对应的路由处理 {method} {endpoint}"
                ))

    def _extract_backend_apis(self, files: dict[str, str]) -> list[dict]:
        """提取后端 API 端点"""
        apis = []
        backend_extensions = self.language_adapter.extensions if self.language_adapter else {'.py'}

        for file_path, content in files.items():
            if Path(file_path).suffix not in backend_extensions:
                continue

            # APIRouter(prefix="/xxx") 的变量名 -> 前缀映射；装饰器路径需拼接前缀
            prefixes = {
                m.group(1): m.group(2)
                for m in re.finditer(
                    r'(\w+)\s*=\s*(?:[\w.]*\.)?APIRouter\s*\(\s*prefix\s*=\s*["\']([^"\']+)["\']',
                    content,
                )
            }

            # 匹配 FastAPI 路由装饰器，变量名不限于 app/router（如 @bp.get、@api_router.post）
            pattern = r'@(\w+)\.(get|post|put|delete|patch)\s*\(\s*["\']([^"\']+)["\']'
            for match in re.finditer(pattern, content):
                router_var, method, path = match.group(1), match.group(2).upper(), match.group(3)
                prefix = prefixes.get(router_var, '')
                if prefix:
                    path = prefix.rstrip('/') + '/' + path.lstrip('/')
                apis.append({
                    'method': method,
                    'path': path,
                    'file': file_path
                })

        return apis

    def _extract_frontend_api_calls(self, files: dict[str, str]) -> list[dict]:
        """提取前端 API 调用"""
        calls = []

        for file_path, content in files.items():
            if not file_path.endswith(('.js', '.ts', '.vue', '.jsx', '.tsx')):
                continue

            # 匹配 fetch/axios 调用
            # fetch("/api/xxx") 或 axios.get("/api/xxx")
            patterns = [
                (r'fetch\s*\(\s*[`"\']([^`"\']+)[`"\']', 'GET'),
                (r'\.(get|post|put|delete|patch)\s*\(\s*[`"\']([^`"\']+)[`"\']', None),
            ]

            for pattern, default_method in patterns:
                for match in re.finditer(pattern, content):
                    if default_method:
                        method = default_method
                        endpoint = match.group(1)
                    else:
                        method = match.group(1).upper()
                        endpoint = match.group(2)
                    # 跳过模板字符串中的变量
                    if '${' in endpoint:
                        continue
                    # 去掉查询串/锚点，便于与后端路由比对
                    endpoint = endpoint.split('?')[0].split('#')[0]
                    calls.append({
                        'endpoint': endpoint,
                        'method': method,
                        'file': file_path
                    })

        return calls

    def _api_endpoint_exists(self, endpoint: str, method: str, apis: list[dict]) -> bool:
        """检查 API 端点是否存在（method + path 二元组匹配）。

        旧实现只比对路径，且用 `startswith` 做前缀判断，会把 `/api/users` 误判为
        `/api/user` 的子路径；同时忽略 HTTP method。改为 method 相等 + 路径正则全匹配
        （`{param}` 段匹配任意单段，其余字符 `re.escape`）。
        """
        for api in apis:
            if api['method'] != method:
                continue
            api_path = api['path']
            # 先按 `{param}` 切分再 escape 字面段，避免 re.escape 把 `{` 转义后再替换
            segments = re.split(r'\{[^}]+\}', api_path)
            pattern = '[^/]+'.join(re.escape(seg) for seg in segments)
            if re.match(f'^{pattern}$', endpoint):
                return True
        return False

    def generate_fixes(self, result: IntegrityResult, generated_files: dict[str, str]) -> dict[str, str]:
        """
        根据验证结果生成修复文件

        生成真实的包初始化文件，而非占位符。
        对于 __init__.py，扫描同目录下的模块并生成 re-export。
        对于 index.ts/js，扫描同目录下的模块并生成 export 语句。

        Args:
            result: 验证结果
            generated_files: 已生成的文件

        Returns:
            需要新增/修改的文件 {文件路径: 文件内容}
        """
        fixes = {}

        # 生成缺失的包入口文件
        for missing in result.missing_files:
            if missing not in generated_files:
                # 父目录本身缺失（没有任何已生成文件位于其下）时不生成孤立入口，
                # 交由父级入口一并补缺。
                parent = str(Path(missing).parent)
                if parent and parent != '.' and not any(
                    f != missing and f.startswith(parent + '/') for f in generated_files
                ):
                    continue
                # 生成入口文件内容
                init_filename = self.language_adapter.package_init_filename if self.language_adapter else '__init__.py'
                if init_filename and missing.endswith(init_filename):
                    fixes[missing] = self._generate_init_content(missing, generated_files)
                elif missing.endswith(('index.js', 'index.ts')):
                    fixes[missing] = self._generate_index_content(missing, generated_files)
                else:
                    continue
                result.fixed_files.append(missing)
                logger.info(f"自动生成修复文件: {missing}")

        return fixes

    def _generate_init_content(self, init_path: str, generated_files: dict[str, str]) -> str:
        """生成真实的 __init__.py 内容：扫描同目录模块并 re-export 符号"""
        parent = str(Path(init_path).parent)
        lines = [f'"""Package {parent.replace("/", ".")}"""\n']

        # 扫描同目录下的其他 .py 文件
        for file_path, content in generated_files.items():
            if file_path == init_path:
                continue
            file_parent = str(Path(file_path).parent)
            if file_parent != parent:
                continue
            if not file_path.endswith('.py') or file_path.endswith('__init__.py'):
                continue
            # 测试模块不是包的业务接口，re-export 会把 pytest 用例
            # （test_add_* 等）暴露成包符号，运行/导入时产生噪声。
            if self._is_test_module(file_path):
                continue

            # 提取模块名
            module_name = Path(file_path).stem

            # 提取顶层符号（类和函数）
            symbols = self._extract_top_level_symbols(content)
            if symbols:
                import_path = f'.{module_name}'
                lines.append(f'from {import_path} import {", ".join(symbols)}')

        if len(lines) == 1:
            # 没有找到可 re-export 的模块
            lines.append('# This package has no public exports yet\n')

        return '\n'.join(lines) + '\n'

    @staticmethod
    def _is_test_module(file_path: str) -> bool:
        path = Path(file_path)
        name = path.name
        return (
            name.startswith("test_")
            or name.endswith("_test.py")
            or "tests" in path.parts
            or "__tests__" in path.parts
        )

    def _generate_index_content(self, index_path: str, generated_files: dict[str, str]) -> str:
        """生成真实的 index.ts/js 内容：扫描同目录模块并 re-export"""
        parent = str(Path(index_path).parent)
        lines = [f'// Package {parent.replace("/", ".")}\n']

        # 扫描同目录下的其他 .ts/.js 文件
        for file_path in generated_files.keys():
            if file_path == index_path:
                continue
            file_parent = str(Path(file_path).parent)
            if file_parent != parent:
                continue
            file_ext = Path(file_path).suffix
            if file_ext not in ('.ts', '.js', '.tsx', '.jsx'):
                continue
            if Path(file_path).stem in ('index', 'package', 'config'):
                continue

            module_name = Path(file_path).stem
            lines.append(f'export * from "./{module_name}";')

        if len(lines) == 1:
            lines.append('// This package has no public exports yet\n')

        return '\n'.join(lines) + '\n'

    @staticmethod
    def _extract_top_level_symbols(content: str) -> list:
        """从 Python 文件中提取顶层类和函数名（AST 解析，忽略注释/字符串）"""
        try:
            tree = ast.parse(content)
        except SyntaxError:
            return []
        symbols = []
        for node in tree.body:
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and not node.name.startswith("_"):
                symbols.append(node.name)
        return symbols
