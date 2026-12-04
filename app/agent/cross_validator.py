"""
CrossValidator - 交叉验证器

核心理念：对于关键文件（认证、核心业务逻辑），
使用两个不同的模型独立生成，然后用第三个模型作为裁判进行对比验证。

工作流程：
1. 使用 Model A 生成代码
2. 使用 Model B 生成代码
3. 使用 Model C（裁判）对比两份代码，选择更好的那个
4. 如果两份代码都有问题，要求裁判生成最终版本
"""

import ast
import asyncio
import contextlib
import json
import logging
import re
from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path
from typing import Any, ClassVar

from app.agent.json_parser import safe_parse_json
from app.agent.refinement_loop import RefinementLoop, RefinementResult
from app.agent.shared_context import SharedContext
from app.utils import call_llm

logger = logging.getLogger(__name__)


# 关键模式匹配：按「词元」而非子串比对，避免 administration 命中 admin、
# accessibility 命中 access、tokenizer 命中 token 之类的假阳性把普通文件送进
# 成本为单模型 3 倍以上的双模型交叉验证。保留少数真正等价的构词变体，
# 让 authorization/authentication 这类文件仍然按安全关键文件处理。
_CRITICAL_PATTERN_VARIANTS = {
    "auth": ("authorization", "authentication", "authorize", "authenticate"),
    "encrypt": ("encryption", "encrypted"),
    "validation": ("validate", "validator"),
    "sanitizer": ("sanitize",),
    "crypto": ("cryptography",),
    "security": ("secure",),
}


def _identifier_tokens(value: str) -> set[str]:
    """把路径/类型拆成小写词元，按分隔符和驼峰边界切分。"""
    tokens: set[str] = set()
    for raw in re.split(r"[^A-Za-z0-9]+", value or ""):
        if not raw:
            continue
        parts = re.findall(r"[A-Z]+(?![a-z])|[A-Z][a-z0-9]*|[a-z0-9]+", raw)
        for part in parts or [raw]:
            tokens.add(part.lower())
    return tokens


def _matches_critical_pattern(tokens: set[str], pattern: str) -> bool:
    pattern = pattern.lower()
    forms = {pattern, f"{pattern}s", f"{pattern}es"}
    forms.update(_CRITICAL_PATTERN_VARIANTS.get(pattern, ()))
    return bool(tokens & forms)


def _target_names(target: ast.AST) -> set[str]:
    """Collect names bound by an assignment/unpacking target."""
    if isinstance(target, ast.Name):
        return {target.id}
    if isinstance(target, (ast.Tuple, ast.List)):
        names: set[str] = set()
        for element in target.elts:
            names.update(_target_names(element))
        return names
    if isinstance(target, ast.Starred):
        return _target_names(target.value)
    return set()


LLM_FIX_ISSUE_PRIORITY = {
    "import_error": 0,
    "missing_module": 1,
    "module_not_imported": 1,
    "module_attribute_not_defined": 2,
    "symbol_not_defined": 2,
    "api_contract": 3,
    "model_mismatch": 4,
    "signature_mismatch": 5,
    "symbol_not_found": 8,
}


def select_llm_fix_issues(
    issues: list[dict[str, str]],
    *,
    max_issues: int = 20,
    max_files: int = 6,
    max_issues_per_file: int = 8,
) -> list[dict[str, str]]:
    """Keep only the highest-value cross-file issues for a small reviewer model."""
    deduped: list[dict[str, str]] = []
    seen = set()
    for issue in issues:
        key = (issue.get("type"), issue.get("file"), issue.get("message"))
        if key in seen:
            continue
        seen.add(key)
        deduped.append(issue)

    ranked = sorted(
        deduped,
        key=lambda item: (
            LLM_FIX_ISSUE_PRIORITY.get(item.get("type", ""), 9),
            item.get("file") or "",
        ),
    )
    selected: list[dict[str, str]] = []
    files_used: list[str] = []
    per_file: dict[str, int] = {}
    for issue in ranked:
        file_path = issue.get("file") or ""
        if file_path not in per_file and len(files_used) >= max_files:
            continue
        if per_file.get(file_path, 0) >= max_issues_per_file:
            continue
        if len(selected) >= max_issues:
            break
        selected.append(issue)
        per_file[file_path] = per_file.get(file_path, 0) + 1
        if file_path not in files_used:
            files_used.append(file_path)
    return selected


def is_review_timeout(exc: BaseException) -> bool:
    """True when a reviewer/judge LLM call timed out and should be skipped."""
    if isinstance(exc, TimeoutError):
        return True
    try:
        import httpx
        if isinstance(exc, httpx.TimeoutException):
            return True
    except Exception:
        pass
    text = str(exc).lower()
    return "timeout" in text or "超时" in text


def _load_cross_validation_config() -> dict[str, Any]:
    """加载交叉验证配置"""
    try:
        config_path = Path(__file__).parent.parent.parent / "data" / "agent_model_config.yaml"
        if config_path.exists():
            from app.utils.model_config_io import load_model_config
            config = load_model_config(config_path)
            return config.get("cross_validation", {})
    except Exception as e:
        logger.warning(f"加载交叉验证配置失败: {e}")
    return {}


@dataclass
class SymbolInfo:
    """符号信息（函数/类/变量）"""
    name: str
    symbol_type: str  # function, class, variable, constant
    file_path: str
    line_number: int
    signature: str | None = None  # 函数签名
    docstring: str | None = None
    is_exported: bool = True  # 是否被导出


@dataclass
class SymbolUsage:
    """符号使用信息"""
    name: str
    file_path: str
    line_number: int
    context: str  # 使用上下文


class CrossValidator:
    """
    交叉验证器 - 对关键文件进行双模型生成 + 裁判选择

    适用于：
    - 认证/授权逻辑（auth, permission, middleware）
    - 核心业务逻辑（payment, order, user_management）
    - 安全相关代码（crypto, encryption, token）
    """

    # 可选的跨文件修复不能无限占用生成请求。免费推理模型偶尔会超过
    # 10 分钟仍不返回，超时后保留已通过主流程校验的文件。
    LLM_FIX_TIMEOUT_SECONDS = 180.0

    # 默认关键文件模式（硬编码兜底）
    DEFAULT_CRITICAL_PATTERNS: ClassVar[list] = [
        "auth", "permission", "middleware", "guard",
        "payment", "order", "billing", "subscription",
        "crypto", "encrypt", "token", "jwt", "oauth",
        "security", "validation", "sanitizer",
        "admin", "role", "access",
    ]

    JUDGE_SYSTEM_PROMPT = """你是一位资深技术评审专家，擅长代码审查和质量评估。

你的任务：
1. 对比同一文件的两份独立实现
2. 从以下维度评估：
   - 安全性：是否有安全漏洞（SQL注入、XSS、命令注入等）
   - 正确性：逻辑是否正确，边界情况是否处理
   - 可读性：命名是否清晰，结构是否合理
   - 完整性：是否实现了所有必要功能
   - 最佳实践：是否遵循框架约定和设计模式
3. 选择更好的一份，或生成改进后的最终版本

输出格式（JSON）：
{
  "winner": "A" / "B" / "merged",
  "reason": "选择理由",
  "issues_A": ["版本A的问题"],
  "issues_B": ["版本B的问题"],
  "final_code": "最终选用的代码（仅当winner为merged时提供）"
}"""

    # 前端在响应对象/数组/字符串上访问的运行时成员，不是后端响应字段。
    # 字段级对比只看 JSON 负载字段，这类成员必须先排除，否则会误报 api_mismatch。
    NON_FIELD_PROPERTY_NAMES = frozenset({
        # fetch Response / Request / Headers
        'json', 'text', 'blob', 'arrayBuffer', 'formData', 'clone',
        'ok', 'status', 'statusText', 'headers', 'body', 'bodyUsed',
        'redirected', 'type', 'url', 'method', 'mode', 'credentials',
        # Promise
        'then', 'catch', 'finally',
        # Array / String / Object / Map / Set
        'length', 'size', 'map', 'filter', 'reduce', 'reduceRight', 'forEach',
        'find', 'findIndex', 'some', 'every', 'includes', 'indexOf', 'lastIndexOf',
        'push', 'pop', 'shift', 'unshift', 'splice', 'slice', 'concat', 'join',
        'split', 'trim', 'trimStart', 'trimEnd', 'replace', 'replaceAll',
        'toLowerCase', 'toUpperCase', 'toString', 'valueOf', 'padStart', 'padEnd',
        'keys', 'values', 'entries', 'has', 'get', 'set', 'add', 'delete', 'clear',
        'sort', 'reverse', 'flat', 'flatMap', 'fill', 'at',
    })

    def __init__(
        self,
        context: SharedContext,
        language_adapter=None,
        api_key_token: str | None = None,
        review_enabled: bool = True,
    ):
        self.context = context
        self.language_adapter = language_adapter
        self.api_key_token = api_key_token
        self.review_enabled = review_enabled

        # 从配置加载关键文件模式
        config = _load_cross_validation_config()
        self.enabled = config.get("enabled", True)
        self.auto_priority_1 = config.get("auto_priority_1", True)
        self.critical_patterns = config.get("critical_patterns", self.DEFAULT_CRITICAL_PATTERNS)

    def is_critical_file(self, file_path: str, file_type: str, priority: int = 5) -> bool:
        """判断文件是否需要交叉验证
        
        Args:
            file_path: 文件路径
            file_type: 文件类型
            priority: 文件优先级（1-5，1为最高）
        """
        if not self.enabled or not self.review_enabled:
            return False
        
        # priority=1 自动加入交叉验证
        if self.auto_priority_1 and priority == 1:
            return True
        
        # priority<=2 且命中关键模式才触发交叉验证
        # priority>2 的文件走单模型 + refinement，不做双模型对抗
        if priority <= 2:
            tokens = _identifier_tokens(file_path) | _identifier_tokens(file_type)
            for pattern in self.critical_patterns:
                if _matches_critical_pattern(tokens, pattern):
                    return True

        return False

    async def validate_and_select(
        self,
        file_path: str,
        file_type: str,
        description: str,
        version_a: str,
        model_a: str,
        version_b: str,
        model_b: str,
        judge_model: str,
        project_context: dict | None = None,
        callback=None
    ) -> tuple[str, str]:
        """
        交叉验证并选择最佳版本

        Returns:
            (最终代码, 获胜模型)
        """
        prompt = f"""请对比以下两份代码实现，选择更好的版本。

文件路径: {file_path}
文件描述: {description}

## 版本 A (由 {model_a} 生成)
```
{version_a}
```

## 版本 B (由 {model_b} 生成)
```
{version_b}
```

请从安全性、正确性、可读性、完整性、最佳实践五个维度评估，
并选择更好的版本或生成改进后的最终版本。"""

        content = ""
        for attempt in range(2):
            try:
                response = await call_llm(
                    model=judge_model,
                    prompt=f"【SYSTEM】\n{self.JUDGE_SYSTEM_PROMPT}\n\n【USER】\n{prompt}",
                    stream=False,
                    max_tokens=8192,
                    thinking_budget=4096,
                    temperature=0.3,  # 裁判需要确定性输出
                    api_key_token=self.api_key_token
                )

                content = response.get("choices", [{}])[0].get("message", {}).get("content", "")
                if content:
                    break
                logger.warning(f"交叉验证裁判返回空内容 (尝试 {attempt + 1}/2)")
            except Exception as e:
                if is_review_timeout(e):
                    raise
                logger.warning(f"交叉验证裁判调用失败 (尝试 {attempt + 1}/2): {e}")

        if not content:
            raise ValueError("cross validator judge was empty")

        from app.agent.utils import strip_leading_file_label

        try:
            result = self._extract_json(content)
            if not result:
                raise ValueError("cross validator judge was not JSON")

            winner = result.get("winner")
            reason = result.get("reason", "")

            if winner == "A":
                logger.info(f"交叉验证选择版本 A ({model_a}): {reason}")
                return strip_leading_file_label(version_a, file_path), model_a
            elif winner == "B":
                logger.info(f"交叉验证选择版本 B ({model_b}): {reason}")
                return strip_leading_file_label(version_b, file_path), model_b
            elif winner == "merged":
                final_code = result.get("final_code")
                if final_code and str(final_code).strip():
                    from app.agent.utils import clean_code_block

                    final_code = clean_code_block(str(final_code))
                    final_code = strip_leading_file_label(final_code, file_path)
                    logger.info(f"交叉验证选择合并版本: {reason}")
                    return final_code, f"{model_a}+{model_b}"
                # 小模型裁判经常声明 merged 却省略（或被截断）final_code。
                # 抛错会让该文件重试耗尽并阻塞全部下游，回退到更完整的版本
                # 才能保住整轮生成。
                logger.warning(
                    "交叉验证裁判选择 merged 但未提供 final_code，回退到更完整的版本: %s",
                    file_path,
                )
                if len(version_b or "") > len(version_a or ""):
                    return strip_leading_file_label(version_b, file_path), model_b
                return strip_leading_file_label(version_a, file_path), model_a
            else:
                raise ValueError(f"cross validator judge winner was invalid: {winner}")

        except Exception as e:
            if isinstance(e, ValueError) and str(e).startswith("cross validator"):
                raise
            logger.error(f"交叉验证失败: {e}")
            raise ValueError("cross validator judge failed") from e

    async def cross_validate_with_refinement(
        self,
        file_path: str,
        file_type: str,
        description: str,
        content_a: str,
        model_a: str,
        content_b: str,
        model_b: str,
        judge_model: str,
        refinement_loop: RefinementLoop,
        project_context: dict | None = None,
        callback=None
    ) -> RefinementResult:
        """
        完整的交叉验证流程：生成 -> 对比 -> 修复

        Returns:
            RefinementResult
        """
        # Step 1: 裁判选择最佳版本
        selected_code, winner_model = await self.validate_and_select(
            file_path=file_path,
            file_type=file_type,
            description=description,
            version_a=content_a,
            model_a=model_a,
            version_b=content_b,
            model_b=model_b,
            judge_model=judge_model,
            project_context=project_context,
            callback=callback
        )

        # Step 2: 对选中版本进行迭代修复
        # A merged label is telemetry, not a provider model identifier.  Keep
        # refinement on the configured judge model so the gateway receives a
        # model name that the provider can resolve.
        refinement_model = judge_model if "+" in winner_model else winner_model
        return await refinement_loop.refine(
            file_path=file_path,
            file_type=file_type,
            description=description,
            initial_content=selected_code,
            model_name=refinement_model,
            project_context=project_context,
            callback=callback
        )


    def _extract_json(self, text: str) -> dict | None:
        """从文本中提取 JSON"""
        try:
            return safe_parse_json(text)
        except ValueError:
            return None

    async def validate_cross_file_consistency(
        self,
        generated_files: dict[str, str],
        architecture: dict[str, Any]
    ) -> list[dict[str, str]]:
        """
        跨文件一致性验证

        验证内容：
        1. 导入验证：所有导入的模块都存在
        2. 符号验证：所有引用的函数/类都存在
        3. API 契约：前端请求与后端响应一致
        4. 数据模型：模型定义与使用一致
        5. 函数签名：调用与定义一致

        Args:
            generated_files: {文件路径: 文件内容}
            architecture: 架构设计

        Returns:
            问题列表
        """
        issues = []

        # 1. 导入验证
        import_issues = self._validate_imports(generated_files)
        issues.extend(import_issues)

        # 2. 符号验证（函数/类名一致性）
        supports_symbol_validation = not self.language_adapter or getattr(
            self.language_adapter,
            "supports_cross_file_symbol_validation",
            True,
        )
        if supports_symbol_validation:
            symbol_issues = self._validate_symbols(generated_files)
            issues.extend(symbol_issues)
            issues.extend(self._validate_module_attributes(generated_files))

        # 3. API 契约验证
        api_issues = self._validate_api_contracts(generated_files, architecture)
        issues.extend(api_issues)

        # 4. 数据模型一致性
        model_issues = self._validate_model_consistency(generated_files)
        issues.extend(model_issues)

        # 5. 函数签名验证
        if supports_symbol_validation:
            signature_issues = self._validate_function_signatures(generated_files)
            issues.extend(signature_issues)

        return issues

    def _validate_module_attributes(self, files: dict[str, str]) -> list[dict[str, str]]:
        """Validate attributes accessed through `import module` bindings.

        `_validate_symbols` only checks bare identifiers, and dotted calls are
        intentionally skipped as member access. That leaves `import hello` plus
        `hello.main()` unverified even though the module never defines `main`.
        """
        from app.agent.utils import (
            python_undefined_module_bases,
            strip_leading_file_label,
        )

        issues: list[dict[str, str]] = []
        seen: set[tuple[str, str, str]] = set()
        module_roots = {
            name.split(".")[0]
            for file_path in files
            if Path(file_path).suffix == ".py"
            for name in (
                Path(file_path).with_suffix("").as_posix().replace("/", "."),
            )
        }
        for file_path, content in files.items():
            if Path(file_path).suffix != ".py" or not content:
                continue
            content = strip_leading_file_label(content, file_path)
            with contextlib.suppress(SyntaxError, ValueError):
                tree = ast.parse(content)
                for root in sorted(python_undefined_module_bases(tree, module_roots)):
                    key = (file_path, root, "__module__")
                    if key in seen:
                        continue
                    seen.add(key)
                    issues.append({
                        "type": "module_not_imported",
                        "file": file_path,
                        "message": f"使用了未导入的模块 '{root}'",
                        "suggestion": f"在 {file_path} 中导入 '{root}'",
                    })
            bindings = self._python_module_bindings(content, file_path, files)
            if not bindings:
                continue
            with contextlib.suppress(SyntaxError, ValueError):
                tree = ast.parse(content)
                for attribute in self._iter_module_attribute_usages(tree, set(bindings)):
                    source_file = bindings[attribute[0]]
                    target = files.get(source_file, "")
                    if target and self._module_supports_dynamic_attributes(source_file, target):
                        continue
                    defined = set(self._extract_file_definitions(target, source_file))
                    defined |= self._python_module_bound_names(target)
                    if attribute[1] in defined:
                        continue
                    if self._module_reexports_everything(target):
                        continue
                    if self._module_attribute_is_submodule(attribute[1], source_file, files):
                        continue
                    key = (file_path, source_file, attribute[1])
                    if key in seen:
                        continue
                    seen.add(key)
                    issues.append({
                        "type": "module_attribute_not_defined",
                        "file": file_path,
                        "message": (
                            f"引用的属性 '{attribute[1]}' 在源模块 {source_file} 中未定义"
                        ),
                        "suggestion": f"在 {source_file} 中定义 '{attribute[1]}'",
                    })
        return issues

    def _python_module_bindings(
        self, content: str, file_path: str, files: dict[str, str]
    ) -> dict[str, str]:
        """Map local names bound by plain `import module` to project files."""
        bindings: dict[str, str] = {}
        if self.language_adapter:
            imports = self.language_adapter.parse_imports(content, file_path)
        else:
            from app.agent.adapters.language_adapter import ImportInfo

            imports = [
                ImportInfo(module=module)
                for module in self._extract_python_imports(content)
            ]
        for imp in imports:
            # Nested `import a.b` binds only `a`, so `a.b` is not a flat module
            # member and cannot be checked against a single file.
            if (
                imp.is_relative
                or imp.symbols
                or not imp.module
                or "." in imp.module
            ):
                continue
            candidates = (
                self.language_adapter.resolve_import_to_file(imp, file_path)
                if self.language_adapter
                else []
            )
            source = next((candidate for candidate in candidates if candidate in files), None)
            if source is None:
                source = self._find_module_in_files(imp.module, files)
            if source is None:
                continue
            local_name = imp.alias or imp.module.split(".")[0]
            bindings[local_name] = source
        return bindings

    @staticmethod
    def _iter_module_attribute_usages(
        tree: ast.AST, bound_names: set[str]
    ) -> list[tuple[str, str]]:
        from app.agent.utils import python_module_attribute_usages

        return python_module_attribute_usages(tree, bound_names)

    @staticmethod
    def _module_supports_dynamic_attributes(file_path: str, content: str) -> bool:
        if Path(file_path).suffix != ".py":
            return False
        try:
            tree = ast.parse(content)
        except SyntaxError:
            return False
        return any(
            isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))
            and node.name == "__getattr__"
            for node in tree.body
        )

    @staticmethod
    def _python_module_bound_names(content: str) -> set[str]:
        """Names bound at module scope beyond simple defs (imports, unpacking)."""
        try:
            tree = ast.parse(content)
        except SyntaxError:
            return set()
        names: set[str] = set()

        def collect(nodes) -> None:
            for node in nodes:
                if isinstance(node, (ast.Import, ast.ImportFrom)):
                    for alias in node.names:
                        if alias.name != "*":
                            names.add(alias.asname or alias.name.split(".")[0])
                elif isinstance(node, ast.Assign):
                    for target in node.targets:
                        names.update(_target_names(target))
                elif isinstance(node, (ast.AnnAssign, ast.AugAssign)):
                    names.update(_target_names(node.target))
                elif isinstance(node, (ast.For, ast.AsyncFor)):
                    names.update(_target_names(node.target))
                    collect(node.body)
                    collect(node.orelse)
                elif isinstance(node, (ast.If, ast.While)):
                    collect(node.body)
                    collect(node.orelse)
                elif isinstance(node, (ast.With, ast.AsyncWith)):
                    for item in node.items:
                        if item.optional_vars is not None:
                            names.update(_target_names(item.optional_vars))
                    collect(node.body)
                elif isinstance(node, ast.Try):
                    collect(node.body)
                    for handler in node.handlers:
                        if handler.name:
                            names.add(handler.name)
                        collect(handler.body)
                    collect(node.orelse)
                    collect(node.finalbody)

        collect(tree.body)
        return names

    @staticmethod
    def _module_reexports_everything(content: str) -> bool:
        try:
            tree = ast.parse(content)
        except SyntaxError:
            return False
        return any(
            isinstance(node, ast.ImportFrom)
            and any(alias.name == "*" for alias in node.names)
            for node in tree.body
        )

    @staticmethod
    def _module_attribute_is_submodule(
        attribute: str, source_file: str, files: dict[str, str]
    ) -> bool:
        package_dir = str(Path(source_file).with_suffix(""))
        return (
            f"{package_dir}/{attribute}.py" in files
            or f"{package_dir}/{attribute}/__init__.py" in files
        )

    def _validate_symbols(self, files: dict[str, str]) -> list[dict[str, str]]:
        """
        验证符号（函数/类/变量）的一致性

        检查：
        1. 导入的符号是否在目标模块中定义
        2. 调用的函数是否在某处定义
        3. 实例化的类是否在某处定义
        """
        issues = []

        # 提取所有符号定义
        all_definitions = self._extract_all_definitions(files)

        # 提取所有符号使用
        all_usages = self._extract_all_usages(files)

        # 标准库/第三方导入的符号无法用项目文件校验，跳过
        external_symbols = {
            file_path: self._external_imported_symbols(content, file_path)
            for file_path, content in files.items()
        }

        # 检查每个使用是否对应一个定义
        for usage in all_usages:
            symbol_name = usage.name

            # 跳过内置函数和常见第三方库符号
            if self._is_builtin_symbol(symbol_name):
                continue

            if symbol_name in external_symbols.get(usage.file_path, set()):
                continue

            # 检查是否有对应的定义
            if symbol_name not in all_definitions:
                # 尝试从导入中查找
                source_file = self._find_symbol_source(symbol_name, usage.file_path, files)
                if source_file:
                    # 符号来自导入的模块，检查该模块是否有定义
                    if symbol_name not in self._extract_file_definitions(files.get(source_file, '')):
                        issues.append({
                            "type": "symbol_not_defined",
                            "file": usage.file_path,
                            "message": f"引用的符号 '{symbol_name}' 在源模块 {source_file} 中未定义",
                            "suggestion": f"在 {source_file} 中添加 '{symbol_name}' 的定义"
                        })
                else:
                    # 符号可能来自当前文件的其他位置
                    if not self._symbol_defined_in_file(symbol_name, usage.file_path, files):
                        issues.append({
                            "type": "symbol_not_found",
                            "file": usage.file_path,
                            "message": f"引用的符号 '{symbol_name}' 未在任何模块中找到定义",
                            "suggestion": f"确保 '{symbol_name}' 已定义或正确导入"
                        })

        return issues

    def _extract_all_definitions(self, files: dict[str, str]) -> dict[str, list[SymbolInfo]]:
        """提取所有文件中的符号定义"""
        definitions = {}
        supported_extensions = self.language_adapter.extensions if self.language_adapter else {'.py'}

        for file_path, content in files.items():
            if Path(file_path).suffix not in supported_extensions:
                continue

            file_defs = self._extract_file_definitions(content, file_path)
            for name, info in file_defs.items():
                if name not in definitions:
                    definitions[name] = []
                definitions[name].append(info)

        return definitions

    def _extract_file_definitions(self, content: str, file_path: str = "") -> dict[str, SymbolInfo]:
        """提取单个文件中的符号定义

        优先委托给 language_adapter.extract_definitions()，支持任何语言。
        fallback 使用通用正则匹配（不只 Python）。
        """
        if not content:
            return {}

        # 优先用 language_adapter（Python/JS/Generic 都支持）
        if self.language_adapter:
            try:
                raw_defs = self.language_adapter.extract_definitions(content)
                return {
                    name: SymbolInfo(
                        name=d.name,
                        symbol_type=d.symbol_type,
                        file_path=file_path,
                        line_number=d.line_number,
                        signature=d.signature,
                        is_exported=d.is_exported,
                    )
                    for name, d in raw_defs.items()
                }
            except Exception as e:
                logger.debug(f"language_adapter.extract_definitions 失败，fallback 到通用正则: {e}")

        # Fallback: 通用正则（覆盖 fn/func/function/def/class/struct/interface/enum/type）
        return self._extract_definitions_generic(content, file_path)

    def _extract_definitions_generic(self, content: str, file_path: str = "") -> dict[str, SymbolInfo]:
        """通用符号定义提取（不依赖特定语言）

        匹配大多数编程语言的常见定义模式：
        - 函数: fn/func/function/def/sub + 名称 + (
        - 类型: class/struct/interface/enum/type/trait + 名称
        - 变量: 模块级别 名称 = 值（不缩进的行）
        """
        definitions = {}
        if not content:
            return definitions

        # 通用函数定义正则
        func_pattern = re.compile(
            r'^(?:(?:pub|public|private|protected|static|async|virtual|override|export|default)\s+)*'
            r'(?:fn|func|function|def|sub|void|int|string|bool|fn)\s+(\w+)\s*\(([^)]*)\)',
            re.IGNORECASE
        )
        # 通用类型定义正则
        class_pattern = re.compile(
            r'^(?:(?:pub|public|private|protected|abstract|static|final|export|default)\s+)*'
            r'(?:class|struct|interface|enum|type|trait|module)\s+(\w+)',
            re.IGNORECASE
        )
        # 排除的关键字（不是真正的函数名）
        _KEYWORDS = {
            'if', 'else', 'for', 'while', 'switch', 'case', 'return', 'break',
            'continue', 'import', 'from', 'package', 'use', 'require', 'include',
            'try', 'catch', 'finally', 'throw', 'new', 'delete', 'typeof',
        }

        lines = content.split('\n')
        for i, line in enumerate(lines, 1):
            stripped = line.strip()

            # 跳过注释
            if not stripped:
                continue
            if stripped.startswith(('//', '#', '/*')):
                continue

            # 函数定义
            func_match = func_pattern.match(stripped)
            if func_match:
                func_name = func_match.group(1)
                signature = func_match.group(2)
                if func_name.lower() not in _KEYWORDS:
                    definitions[func_name] = SymbolInfo(
                        name=func_name,
                        symbol_type="function",
                        file_path=file_path,
                        line_number=i,
                        signature=signature,
                        is_exported=not func_name.startswith('_'),
                    )
                    continue

            # 类型定义
            class_match = class_pattern.match(stripped)
            if class_match:
                class_name = class_match.group(1)
                if class_name.lower() not in _KEYWORDS:
                    definitions[class_name] = SymbolInfo(
                        name=class_name,
                        symbol_type="class",
                        file_path=file_path,
                        line_number=i,
                        is_exported=not class_name.startswith('_'),
                    )
                    continue

            # 模块级别变量定义（不缩进的行，且不是 import/from）
            if not line.startswith(' ') and not line.startswith('\t'):
                var_match = re.match(r'^(\w+)\s*[:=]', stripped)
                if var_match:
                    var_name = var_match.group(1)
                    if var_name.lower() not in _KEYWORDS and var_name not in ('import', 'from', 'package', 'use'):
                        definitions[var_name] = SymbolInfo(
                            name=var_name,
                            symbol_type="variable",
                            file_path=file_path,
                            line_number=i,
                            is_exported=not var_name.startswith('_'),
                        )

        return definitions

    def _extract_all_usages(self, files: dict[str, str]) -> list[SymbolUsage]:
        """提取所有文件中的符号使用

        按适配器扩展名过滤，与 _extract_all_definitions 保持一致。否则全栈项目里
        JS 文件会被 Python 适配器当成"符号未定义"，产生跨语言误报。
        GenericLanguageAdapter 的 extensions 为空，此时不过滤。
        """
        usages = []
        supported_extensions = self.language_adapter.extensions if self.language_adapter else {'.py'}
        for file_path, content in files.items():
            if supported_extensions and Path(file_path).suffix not in supported_extensions:
                continue
            file_usages = self._extract_file_usages(content, file_path)
            usages.extend(file_usages)
        return usages

    def _extract_file_usages(self, content: str, file_path: str) -> list[SymbolUsage]:
        """提取单个文件中的符号使用"""
        usages = []
        lines = content.split('\n')

        # 通用定义行检测（跳过定义行本身，避免把定义当成使用）
        # 覆盖 export default function/class 这类带 default 修饰的定义
        _DEF_LINE_RE = re.compile(
            r'^\s*(?:(?:pub|public|private|protected|static|async|virtual|override|export|default)\s+)*'
            r'(?:fn|func|function|def|class|struct|interface|enum|type|trait|module)\s+\w+',
            re.IGNORECASE
        )
        # JS/TS 方法定义：可选修饰符 + 名称 + 参数列表 + 行尾 `{`
        _METHOD_DEF_RE = re.compile(
            r'^\s*(?:(?:public|private|protected|static|async|readonly|override)\s+)*'
            r'(?:get\s+|set\s+)?\w+\s*\([^)]*\)\s*\{$'
        )

        for i, line in enumerate(lines, 1):
            stripped = line.strip()

            # 跳过注释和定义行
            if not stripped:
                continue
            if stripped.startswith(('//', '#', '/*')):
                continue
            if _DEF_LINE_RE.match(stripped):
                continue
            # JS/TS 方法定义与对象方法简写（`increment() {`、`async run() {`、
            # `get value() {`）不是调用，末尾的 `{` 用来与普通调用区分。
            if _METHOD_DEF_RE.match(stripped):
                continue

            # 匹配函数调用与类实例化。
            # 带点号的调用（obj.method()、module.func()、@app.route()）是成员
            # 引用，无法用文件级定义校验，跳过以免误报。
            for match in re.finditer(r'(\w+)\s*\(', stripped):
                name = match.group(1)
                if match.start() > 0 and stripped[match.start() - 1] == '.':
                    continue
                if name[0].isupper() or not self._is_builtin_symbol(name):
                    usages.append(SymbolUsage(
                        name=name,
                        file_path=file_path,
                        line_number=i,
                        context=stripped[:100]
                    ))

        return usages

    def _is_builtin_symbol(self, name: str) -> bool:
        """判断是否是内置符号或常见第三方库符号"""
        builtins = {
            # Python 内置函数
            'print', 'len', 'range', 'int', 'str', 'float', 'list', 'dict', 'set',
            'tuple', 'bool', 'type', 'isinstance', 'issubclass', 'hasattr', 'getattr',
            'setattr', 'delattr', 'super', 'property', 'staticmethod', 'classmethod',
            'enumerate', 'zip', 'map', 'filter', 'sorted', 'reversed', 'any', 'all',
            'min', 'max', 'sum', 'abs', 'round', 'pow', 'divmod', 'hex', 'oct', 'bin',
            'chr', 'ord', 'ascii', 'repr', 'format', 'input', 'open', 'id', 'hash',
            'callable', 'iter', 'next', 'slice', 'object', 'None', 'True', 'False',
            'Exception', 'ValueError', 'TypeError', 'KeyError', 'IndexError',
            'AttributeError', 'ImportError', 'RuntimeError', 'StopIteration',
            # FastAPI/Pydantic
            'FastAPI', 'APIRouter', 'Depends', 'HTTPException', 'Query', 'Path', 'Body',
            'Header', 'UploadFile', 'File', 'Form', 'BackgroundTasks', 'Request', 'Response',
            'BaseModel', 'Field', 'validator', 'root_validator',
            # SQLAlchemy
            'Column', 'Integer', 'String', 'Boolean', 'DateTime', 'Float', 'Text', 'LargeBinary',
            'ForeignKey', 'relationship', 'backref', 'create_engine', 'sessionmaker',
            'declarative_base', 'Session', 'Base',
            # SQLAlchemy 模块路径
            'ext', 'orm', 'sql', 'types', 'engine', 'pool', 'dialects', 'declarative',
            # 常见方法
            'append', 'extend', 'insert', 'remove', 'pop', 'clear', 'sort',
            'update', 'keys', 'values', 'items', 'get', 'setdefault',
            'join', 'split', 'strip', 'replace', 'find', 'startswith', 'endswith',
            'upper', 'lower', 'title', 'capitalize',
            'read', 'write', 'close', 'flush', 'include_router',
            # 常见属性（模块别名或实例属性）
            'router', 'app', 'db', 'session', 'request', 'response',
            # 模块别名（通常在 import 时定义）
            'models', 'database', 'schemas', 'crud', 'routers',
            # 前端常见符号（Vue/React/JS）
            'ref', 'reactive', 'computed', 'watch', 'onMounted', 'onUnmounted',
            'defineComponent', 'defineProps', 'defineEmits', 'toRef', 'toRefs',
            'provide', 'inject', 'nextTick', 'useRoute', 'useRouter',
            'useState', 'useEffect', 'useContext', 'useCallback', 'useMemo',
            'createElement', 'createApp', 'createVNode', 'h', 'Fragment',
            'PropTypes', 'Component', 'PureComponent', 'memo', 'forwardRef',
            # 浏览器/JS 运行时全局（非项目定义，文件级校验无法覆盖）
            'fetch', 'console', 'document', 'window', 'navigator', 'location',
            'localStorage', 'sessionStorage', 'history', 'screen',
            'alert', 'confirm', 'prompt', 'setTimeout', 'clearTimeout',
            'setInterval', 'clearInterval', 'requestAnimationFrame',
            'cancelAnimationFrame', 'queueMicrotask', 'structuredClone',
            'parseInt', 'parseFloat', 'isNaN', 'isFinite', 'encodeURIComponent',
            'decodeURIComponent', 'encodeURI', 'decodeURI', 'btoa', 'atob',
            'Promise', 'JSON', 'Object', 'Array', 'Number', 'Math', 'Date', 'RegExp', 'Error', 'RangeError',
            'Map', 'Set', 'WeakMap', 'WeakSet', 'Symbol', 'Proxy', 'Reflect',
            'URL', 'URLSearchParams', 'Blob', 'FileReader', 'FormData',
            'Headers', 'AbortController', 'EventSource',
            'WebSocket', 'IntersectionObserver', 'ResizeObserver', 'MutationObserver',
            'require', 'module', 'exports', 'process', 'global', 'Buffer',
            'axios', 'swr', 'dayjs', 'moment',
            # CSS/HTML 常见属性
            'className', 'style', 'innerHTML', 'textContent',
            'addEventListener', 'removeEventListener', 'querySelector',
            'querySelectorAll', 'getElementById', 'getElementsByClassName',
            # 常见常量和配置
            'DEBUG', 'SECRET_KEY', 'DATABASE_URL', 'ALLOWED_HOSTS',
            'CORS_ORIGINS', 'API_PREFIX', 'PROJECT_NAME', 'VERSION',
            # 常见装饰器和函数
            'post', 'put', 'delete', 'patch',
            'on', 'emit', 'unwatch',
            # 测试相关
            'pytest', 'unittest', 'mock', 'fixture',
            'assert', 'assertEqual', 'assertRaises', 'assertIn',
            # 日志相关
            'logger', 'logging', 'getLogger', 'info', 'debug', 'warning', 'error',
            # 异步相关
            'async', 'await', 'asyncio', 'aiohttp', 'async_session',
            # 语句关键字（不是用户定义的符号）
            # Python
            'not', 'and', 'or', 'is', 'lambda', 'del', 'nonlocal',
            'pass', 'raise', 'from', 'as', 'elif', 'except',
            # JS/TS
            'if', 'else', 'for', 'while', 'do', 'switch', 'case', 'default',
            'try', 'catch', 'finally', 'throw', 'return', 'break', 'continue',
            'typeof', 'instanceof', 'new', 'void', 'in', 'of', 'with', 'yield',
            'function', 'class', 'const', 'let', 'var', 'import', 'export',
            'extends', 'static', 'this',
            # 类型注解
            'Optional', 'List', 'Dict', 'Tuple', 'Union', 'Any',
            'Literal', 'Type', 'ClassVar', 'Final', 'Annotated',
            # 其他常见符号
            'json', 'os', 'sys', 'path', 'datetime', 'timedelta',
            'uuid', 'hashlib', 'base64', 'secrets', 'time',
            'PurePath', 'PosixPath', 'WindowsPath',
        }
        return name in builtins

    def _external_imported_symbols(self, content: str, file_path: str) -> set[str]:
        """本文件从标准库/第三方导入的符号名，这些符号无法用项目文件校验。"""
        adapter = self.language_adapter
        if not adapter or not content:
            return set()
        try:
            imports = adapter.parse_imports(content, file_path)
        except Exception as exc:
            logger.debug(f"parse_imports 失败，跳过外部导入判定: {exc}")
            return set()
        symbols: set[str] = set()
        for imp in imports:
            if imp.is_relative or adapter.is_project_module(imp.module):
                continue
            symbols.update(imp.symbols or [])
            if imp.alias:
                symbols.add(imp.alias)
        return symbols

    def _find_symbol_source(self, symbol_name: str, usage_file: str, files: dict[str, str]) -> str | None:
        """查找符号的源文件"""
        content = files.get(usage_file, '')
        if not content:
            return None

        # 使用语言适配器解析导入
        if self.language_adapter:
            imports = self.language_adapter.parse_imports(content, usage_file)

            for imp in imports:
                # 检查是否导入了目标符号
                if symbol_name in imp.symbols or '*' in imp.symbols or not imp.symbols:
                    # 解析导入路径为文件路径
                    candidates = self.language_adapter.resolve_import_to_file(imp, usage_file)
                    for candidate in candidates:
                        if candidate in files:
                            return candidate

        # Fallback: 通用导入解析
        for line in content.split('\n'):
            line = line.strip()

            # from xxx import yyy (Python 风格)
            match = re.match(r'^from\s+([\w.]+)\s+import\s+(.+)', line)
            if match:
                module = match.group(1)
                imports = [s.strip() for s in match.group(2).split(',')]

                for imp in imports:
                    parts = imp.split(' as ')
                    imported_name = parts[-1].strip()
                    if imported_name == symbol_name or imported_name == '*':
                        if self.language_adapter:
                            from app.agent.adapters.language_adapter import ImportInfo
                            imp_info = ImportInfo(module=module, is_relative=False)
                            candidates = self.language_adapter.resolve_import_to_file(imp_info, "")
                            for candidate in candidates:
                                if candidate in files:
                                    return candidate
                        else:
                            # 通用 fallback：从项目文件中推断扩展名
                            found = self._find_module_in_files(module, files)
                            if found:
                                return found

            # import xxx (Go/Java/Rust 风格)
            match = re.match(r'^import\s+["\']([^"\']+)["\']', line)
            if match:
                module = match.group(1)
                if self.language_adapter:
                    from app.agent.adapters.language_adapter import ImportInfo
                    imp_info = ImportInfo(module=module, is_relative=False)
                    candidates = self.language_adapter.resolve_import_to_file(imp_info, "")
                    for candidate in candidates:
                        if candidate in files:
                            return candidate
                else:
                    found = self._find_module_in_files(module, files)
                    if found:
                        return found

            # use xxx (Rust 风格)
            match = re.match(r'^use\s+([\w:]+)', line)
            if match:
                module = match.group(1).replace('::', '/')
                found = self._find_module_in_files(module, files)
                if found:
                    return found

        return None

    def _find_module_in_files(self, module: str, files: dict[str, str]) -> str | None:
        """在已生成文件中查找模块路径（通用，不依赖语言）

        从项目文件中推断实际使用的扩展名，逐一尝试。
        """
        path_form = module.replace('.', '/')

        # 精确匹配
        if path_form in files:
            return path_form

        # 从项目文件中收集所有使用的扩展名
        extensions = set()
        for fp in files:
            if '.' in fp:
                ext = '.' + fp.rsplit('.', 1)[1]
                extensions.add(ext)

        # 常见扩展名（如果项目文件中没有收集到，用这些作为兜底）
        if not extensions:
            extensions = {'.py', '.js', '.ts', '.go', '.rs', '.java', '.kt', '.rb'}

        # 尝试 path + ext 和 path/__init__ + ext
        init_names = ['__init__', 'index', 'mod', 'lib']
        for ext in extensions:
            if f"{path_form}{ext}" in files:
                return f"{path_form}{ext}"
            for init_name in init_names:
                if f"{path_form}/{init_name}{ext}" in files:
                    return f"{path_form}/{init_name}{ext}"

        return None

    def _symbol_defined_in_file(self, symbol_name: str, file_path: str, files: dict[str, str]) -> bool:
        """检查符号是否在指定文件中定义"""
        content = files.get(file_path, '')
        if not content:
            return False

        definitions = self._extract_file_definitions(content)
        return symbol_name in definitions

    def _validate_function_signatures(self, files: dict[str, str]) -> list[dict[str, str]]:
        """
        验证函数签名一致性

        检查：
        1. 函数调用的参数是否与定义匹配
        2. 必需参数是否都已提供
        """
        issues = []

        # 按文件收集函数定义：跨文件同名函数签名的定义不同，
        # 只按名字汇总会让后一个文件覆盖前一个，导致调用点用错签名而误报。
        defs_by_file: dict[str, dict[str, Any]] = {}
        name_owners: dict[str, list[str]] = {}
        for file_path, content in files.items():
            if self.language_adapter:
                defs = self.language_adapter.extract_definitions(content)
            else:
                # Fallback: 通用规则
                supported_extensions = self.language_adapter.extensions if self.language_adapter else {'.py'}
                if Path(file_path).suffix not in supported_extensions:
                    continue
                defs = self._extract_file_definitions(content, file_path)

            local = {
                name: info
                for name, info in defs.items()
                if info.symbol_type == "function"
            }
            if not local:
                continue
            defs_by_file[file_path] = local
            for name in local:
                name_owners.setdefault(name, []).append(file_path)

        # 检查函数调用
        for file_path, content in files.items():
            for func_name, call_args in self._iter_call_sites(content, file_path):
                local_defs = defs_by_file.get(file_path, {})
                if func_name in local_defs:
                    func_info = local_defs[func_name]
                else:
                    # 本文件没有定义时，只有全项目唯一同名定义才能确定签名，
                    # 多个候选无法判定，宁可跳过也不要误报。
                    owners = name_owners.get(func_name, [])
                    if len(owners) != 1:
                        continue
                    func_info = defs_by_file[owners[0]][func_name]

                if not func_info.signature:
                    continue

                # 调用点使用 *args / **kwargs 展开时，实参个数静态未知，
                # 无法判断是否缺参，跳过本次数量校验。
                if any(arg.startswith('*') for arg in self._split_top_level_args(call_args)):
                    continue

                # 提取定义中的参数
                defined_params = self._extract_function_params(func_info.signature)
                # 提取调用中的参数
                call_params = self._extract_call_params(call_args)
                positional_count = self._count_positional_args(call_args)

                # 检查必需参数是否都已提供
                # 位置参数按定义顺序占用必需参数，避免把 f(x) 误报为缺少参数
                for param_name, param_default in defined_params.items():
                    if param_default is not None or param_name == 'self':
                        continue
                    if param_name in call_params:
                        continue
                    if positional_count > 0:
                        positional_count -= 1
                        continue
                    issues.append({
                        "type": "missing_argument",
                        "file": file_path,
                        "message": f"函数 '{func_name}' 缺少必需参数: {param_name}",
                        "suggestion": f"在调用 {func_name}() 时提供参数 '{param_name}'"
                    })

        return issues

    def _extract_function_params(self, signature: str) -> dict[str, str | None]:
        """提取函数参数"""
        params = {}

        # 分割参数
        for param in signature.split(','):
            param = param.strip()
            if not param or param in ('self', 'cls'):
                continue
            # *args / **kwargs 是可变参数，调用方无需显式提供，不能作为
            # 必需参数参与缺参校验。
            if param.startswith('*'):
                continue

            # 处理默认值
            if '=' in param:
                name, default = param.split('=', 1)
                params[name.strip()] = default.strip()
            else:
                # 处理类型注解
                name = param.split(':')[0].strip()
                params[name] = None

        return params

    _CALL_NAME_RE = re.compile(r'([A-Za-z_]\w*)\s*\(')

    def _iter_call_sites(self, content: str, file_path: str) -> Iterator[tuple[str, str]]:
        """产出真实调用点的 (函数名, 实参文本)。

        三处与朴素正则的区别，都是为了消除误报：
        1. 先屏蔽注释与字符串字面量中的示例调用（Python 可 tokenize）；
        2. 跳过属性/方法调用 `obj.method()` 与装饰器，它们不是模块级函数调用；
        3. 用括号配对截取完整实参，`f(g(1), 2)` 不会被第一个 `)` 提前截断。
        """
        # 字符串实参填充为 'x'，保留"这是一个参数"的结构，只是不解析其内容
        masked = self._mask_python_noncode(content, file_path, fill='x')
        for match in self._CALL_NAME_RE.finditer(masked):
            start = match.start()
            if start > 0 and masked[start - 1] in ('.', '@'):
                continue
            # 跳过 `def name(` / `async def name(` 声明本身
            line_start = masked.rfind('\n', 0, start) + 1
            if masked[line_start:start].strip() in ('def', 'async def'):
                continue

            depth = 0
            end = None
            for index in range(match.end() - 1, len(masked)):
                char = masked[index]
                if char == '(':
                    depth += 1
                elif char == ')':
                    depth -= 1
                    if depth == 0:
                        end = index
                        break
            if end is None:
                continue
            yield match.group(1), masked[match.end():end]

    def _split_top_level_args(self, call_args: str) -> list[str]:
        """按顶层逗号切分实参，忽略嵌套括号与字符串内的逗号。"""
        args: list[str] = []
        chunk: list[str] = []
        depth = 0
        quote = ''
        index = 0
        while index < len(call_args):
            char = call_args[index]
            if quote:
                chunk.append(char)
                if char == '\\' and index + 1 < len(call_args):
                    chunk.append(call_args[index + 1])
                    index += 2
                    continue
                if char == quote:
                    quote = ''
                index += 1
                continue
            if char in ('"', "'", '`'):
                quote = char
            elif char in '([{':
                depth += 1
            elif char in ')]}':
                depth -= 1
            elif char == ',' and depth == 0:
                args.append(''.join(chunk).strip())
                chunk = []
                index += 1
                continue
            chunk.append(char)
            index += 1

        tail = ''.join(chunk).strip()
        if tail:
            args.append(tail)
        return [arg for arg in args if arg]

    def _extract_call_params(self, call_args: str) -> set[str]:
        """提取调用参数"""
        params = set()

        for arg in self._split_top_level_args(call_args):
            arg = arg.strip()
            if not arg:
                continue

            # 处理关键字参数。`x == 1`、`x >= 1` 是比较表达式，属于位置参数，
            # 只识别顶层单个 `=`。
            name = self._keyword_arg_name(arg)
            if name is not None:
                params.add(name)

        return params

    @staticmethod
    def _keyword_arg_name(arg: str) -> str | None:
        """返回顶层关键字参数的名称，比较表达式返回 None。"""
        depth = 0
        quote = ''
        index = 0
        while index < len(arg):
            char = arg[index]
            if quote:
                if char == '\\':
                    index += 2
                    continue
                if char == quote:
                    quote = ''
                index += 1
                continue
            if char in ('"', "'", '`'):
                quote = char
            elif char in '([{':
                depth += 1
            elif char in ')]}':
                depth -= 1
            elif char == '=' and depth == 0:
                prev = arg[index - 1] if index > 0 else ''
                nxt = arg[index + 1] if index + 1 < len(arg) else ''
                if prev not in ('=', '!', '<', '>', ':') and nxt != '=':
                    name = arg[:index].strip()
                    return name if name.isidentifier() else None
                return None
            index += 1
        return None

    def _count_positional_args(self, call_args: str) -> int:
        """统计位置参数个数（关键字参数与 * 展开不计入）"""
        count = 0
        for arg in self._split_top_level_args(call_args):
            arg = arg.strip()
            if not arg or arg.startswith('*') or self._keyword_arg_name(arg) is not None:
                continue
            count += 1
        return count

    def _validate_imports(self, files: dict[str, str]) -> list[dict[str, str]]:
        """验证导入语句

        优先使用 language_adapter，fallback 使用通用正则（不只 Python）。
        """
        issues = []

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
                        exists = self._package_dir_exists_in_files(imp.module, files)

                    if not exists:
                        issues.append({
                            "type": "import_error",
                            "file": file_path,
                            "message": f"导入的模块不存在: {imp.module}",
                            "suggestion": f"确保 {imp.module} 已在 file_plan 中定义"
                        })
            else:
                # Fallback: 通用导入检查（不只 Python）
                imports = self._extract_imports_generic(content)

                for imp in imports:
                    # 跳过相对导入和第三方库
                    if imp.startswith('.') or self._is_third_party(imp):
                        continue

                    # 检查导入的模块是否存在
                    if not self._module_exists_in_files(imp, files):
                        issues.append({
                            "type": "import_error",
                            "file": file_path,
                            "message": f"导入的模块不存在: {imp}",
                            "suggestion": f"确保 {imp} 已在 file_plan 中定义"
                        })

        return issues

    def _extract_imports_generic(self, content: str) -> list[str]:
        """通用导入提取（不依赖特定语言）

        匹配大多数语言的导入模式：
        - from xxx import (Python)
        - import xxx (Go, Java, Kotlin, Swift, Python)
        - require('xxx') (Node.js)
        - use xxx (Rust)
        - #include xxx (C/C++)
        - using xxx (C#)
        """
        imports = []
        if not content:
            return imports

        patterns = [
            r'^from\s+([\w.]+)\s+import',          # Python from import
            r'^import\s+["\']([^"\']+)["\']',       # Go import "pkg"
            r'^import\s+([\w.]+)',                   # Java/Kotlin/Swift import
            r'^use\s+([\w:]+)',                      # Rust use
            r'^#include\s+[<"]([^>"]+)[>"]',         # C/C++ #include
            r'^using\s+([\w.]+)\s*;',                # C# using
            r'^.*?\brequire\s*\(\s*["\']([^"\']+)["\']', # Node.js require
        ]

        for line in content.split('\n'):
            line = line.strip()
            # `#include` 以 # 开头，是有效导入，不能按注释跳过。
            if line.startswith(('//', '/*')) or (
                line.startswith('#') and not line.startswith('#include')
            ):
                continue

            for pattern in patterns:
                match = re.match(pattern, line)
                if match:
                    module = match.group(1)
                    imports.append(module)
                    break

        return imports

    def _extract_python_imports(self, content: str) -> list[str]:
        """提取 Python 文件中的导入"""
        imports = []

        # 匹配 import xxx 和 from xxx import yyy
        patterns = [
            r'^import\s+([\w.]+)',
            r'^from\s+([\w.]+)\s+import',
        ]

        for line in content.split('\n'):
            line = line.strip()
            if line.startswith('#'):
                continue

            for pattern in patterns:
                match = re.match(pattern, line)
                if match:
                    module = match.group(1)
                    imports.append(module)

        return imports

    def _is_third_party(self, module: str) -> bool:
        """判断是否是第三方库"""
        third_party = {
            'fastapi', 'flask', 'django', 'sqlalchemy', 'pydantic',
            'uvicorn', 'gunicorn', 'requests', 'httpx', 'aiohttp',
            'numpy', 'pandas', 'torch', 'pytest', 'celery',
            'redis', 'pymongo', 'jwt', 'jose', 'passlib',
            'starlette', 'orjson', 'alembic',
        }
        top_level = module.split('.')[0]
        return top_level in third_party

    def _module_exists_in_files(self, module: str, files: dict[str, str]) -> bool:
        """检查模块是否在文件中存在

        优先使用 language_adapter，fallback 使用通用查找（从项目文件推断扩展名）。
        """
        # 使用语言适配器
        if self.language_adapter:
            from app.agent.adapters.language_adapter import ImportInfo
            imp = ImportInfo(module=module, is_relative=False)
            candidates = self.language_adapter.resolve_import_to_file(imp, "")
            if any(c in files for c in candidates):
                return True

        # 通用 fallback：从项目文件中推断扩展名
        result = self._find_module_in_files(module, files)
        if result is not None:
            return True
        # 没有 __init__ 的目录在 Python 3 中是合法的命名空间包
        return self._package_dir_exists_in_files(module, files)

    def _package_dir_exists_in_files(self, module: str, files: dict[str, str]) -> bool:
        """模块路径是否对应一个包含已生成文件的包目录。

        没有 __init__.py 的目录在 Python 3 中是合法的命名空间包，
        `from app import models` 在 app/models.py 存在时即可导入，
        因此不能因为缺少包入口文件就判定导入的模块不存在。
        """
        if not module:
            return False
        prefix = module.replace('.', '/') + '/'
        return any(path.startswith(prefix) for path in files)

    def _validate_api_contracts(
        self,
        files: dict[str, str],
        architecture: dict[str, Any]
    ) -> list[dict[str, str]]:
        """验证 API 契约一致性"""
        issues = []

        # 提取后端 API 定义
        backend_apis = self._extract_backend_api_specs(files)

        # 提取前端 API 调用
        frontend_calls = self._extract_frontend_api_calls(files)

        # 检查前端调用的字段与后端响应是否一致
        for call in frontend_calls:
            endpoint = call['endpoint']
            file_path = call['file']
            used_fields = call.get('fields', [])

            # 查找对应的后端 API
            backend_api = self._find_matching_api(endpoint, backend_apis)
            if backend_api:
                response_fields = backend_api.get('response_fields', [])
                # 检查前端使用的字段是否在后端响应中
                for field in used_fields:
                    if field not in response_fields and response_fields:
                        issues.append({
                            "type": "api_mismatch",
                            "file": file_path,
                            "message": f"前端使用了后端未返回的字段: {field}",
                            "suggestion": f"确保后端 API {endpoint} 返回 {field} 字段"
                        })

        return issues

    def _extract_backend_api_specs(self, files: dict[str, str]) -> list[dict]:
        """提取后端 API 规范"""
        apis = []
        backend_extensions = self.language_adapter.extensions if self.language_adapter else {'.py'}

        for file_path, content in files.items():
            if Path(file_path).suffix not in backend_extensions:
                continue

            # 匹配 Pydantic 响应模型
            response_models = {}
            model_pattern = r'class\s+(\w+)\s*\(BaseModel\):([\s\S]*?)(?=class|\Z)'
            for match in re.finditer(model_pattern, content):
                model_name = match.group(1)
                model_body = match.group(2)
                fields = re.findall(r'(\w+)\s*:', model_body)
                response_models[model_name] = fields

            # 匹配路由定义
            route_pattern = r'@(?:app|router)\.(get|post|put|delete)\s*\(\s*["\']([^"\']+)["\'].*?response_model\s*=\s*(\w+)'
            for match in re.finditer(route_pattern, content):
                method = match.group(1).upper()
                path = match.group(2)
                model_name = match.group(3)

                apis.append({
                    'method': method,
                    'path': path,
                    'response_model': model_name,
                    'response_fields': response_models.get(model_name, []),
                    'file': file_path
                })

        return apis

    def _extract_frontend_api_calls(self, files: dict[str, str]) -> list[dict]:
        """提取前端 API 调用及其响应字段访问。

        字段访问只统计响应体变量上的属性。此前对端点后 500 字符内所有 `.xxx`
        都当作响应字段，会把 fetch 之后无关对象的属性（如 `config.pageTitle`、
        `navigator.userAgent`）误报成后端未返回的字段。
        """
        calls = []

        for file_path, content in files.items():
            if not file_path.endswith(('.js', '.ts', '.vue', '.jsx', '.tsx')):
                continue

            # 匹配 fetch/axios 调用和后续的字段访问
            patterns = [
                (r'fetch\s*\(\s*[`"\']([^`"\']+)[`"\']', 'fetch'),
                (r'axios\.\w+\s*\(\s*[`"\']([^`"\']+)[`"\']', 'axios'),
            ]

            for pattern, _source in patterns:
                for match in re.finditer(pattern, content):
                    endpoint = match.group(1)
                    if '${' in endpoint:
                        continue

                    # 响应变量赋值通常写在调用之前（`const res = await
                    # axios.get(...)`），窗口必须向前回看，否则 axios 的
                    # 响应字段永远不会被识别，契约校验被静默跳过。
                    surrounding = content[max(0, match.start() - 200):match.end() + 800]
                    body_vars: dict[str, str] = {}
                    # fetch: data = await res.json() / const data = await res.json()
                    for var in re.findall(
                        r'(\w+)\s*=\s*await\s+[\w.$]+\.json\s*\(\s*\)', surrounding
                    ):
                        body_vars[var] = var
                    # axios: res = await axios.get(...)，响应字段在 res.data 上
                    for var in re.findall(
                        r'(\w+)\s*=\s*await\s+axios\b', surrounding
                    ):
                        body_vars[var] = f'{var}.data'

                    fields = []
                    for prefix in set(body_vars.values()):
                        for field in re.findall(
                            rf'\b{re.escape(prefix)}\s*\.\s*(\w+)', surrounding
                        ):
                            if field not in self.NON_FIELD_PROPERTY_NAMES:
                                fields.append(field)

                    calls.append({
                        'endpoint': endpoint,
                        'file': file_path,
                        'fields': list(set(fields))
                    })

        return calls

    def _find_matching_api(self, endpoint: str, apis: list[dict]) -> dict | None:
        """查找匹配的后端 API

        三级匹配，先精确后宽松，避免被顺序影响：
        1. 忽略末尾斜杠的精确匹配
        2. 路径参数匹配（/api/items/{id} 匹配 /api/items/5）
        3. 前端路径落在某条路由的子路径下
        """
        target = endpoint.rstrip('/')

        for api in apis:
            if api['path'].rstrip('/') == target:
                return api

        for api in apis:
            api_pattern = re.sub(r'\{[^}]+\}', r'[^/]+', api['path'].rstrip('/'))
            if re.match(f'^{api_pattern}$', target):
                return api

        for api in apis:
            api_path = api['path'].rstrip('/')
            if api_path and target.startswith(f'{api_path}/'):
                return api

        return None

    def _validate_model_consistency(self, files: dict[str, str]) -> list[dict[str, str]]:
        r"""验证数据模型一致性

        只比较模型调用顶层的关键字实参。此前用非贪婪 `([\s\S]*?)\)` 提取实参，
        会在第一个右括号处截断，字段值里的嵌套调用（`Item(id=parse(raw=1))`）
        会把内层参数误判为模型字段。
        """
        issues = []

        # 提取所有模型定义
        model_defs = self._extract_model_definitions(files)

        # 检查模型使用是否与定义一致
        supported_extensions = self.language_adapter.extensions if self.language_adapter else {'.py'}
        for file_path, content in files.items():
            if Path(file_path).suffix not in supported_extensions:
                continue

            # 屏蔽注释与字符串，避免把示例代码当成真实实例化
            scan_content = self._mask_python_noncode(content, file_path)

            # 检查模型实例化的字段是否与定义一致
            for model_name, model_info in model_defs.items():
                if model_name not in scan_content:
                    continue

                defined_fields = model_info['fields']
                # 用完整标识符匹配，避免 LineItem(...) 被当成 Item(...)
                init_pattern = rf'\b{re.escape(model_name)}\s*\('
                for match in re.finditer(init_pattern, scan_content):
                    init_body = self._balanced_paren_body(scan_content, match.end() - 1)
                    if init_body is None:
                        continue
                    # 只看顶层关键字实参，跳过字段值里嵌套调用的参数
                    for arg in self._split_top_level_args(init_body):
                        if '=' not in arg:
                            continue
                        field = arg.split('=', 1)[0].strip()
                        if not field.isidentifier() or field == 'self':
                            continue
                        if field not in defined_fields:
                            issues.append({
                                "type": "model_mismatch",
                                "file": file_path,
                                "message": f"模型 {model_name} 未定义字段: {field}",
                                "suggestion": f"在 {model_info['file']} 中添加 {field} 字段定义"
                            })

        return issues

    @staticmethod
    def _balanced_paren_body(content: str, open_index: int) -> str | None:
        """返回 open_index 处 '(' 配对括号内的文本，未配对时返回 None"""
        depth = 0
        for index in range(open_index, len(content)):
            char = content[index]
            if char == '(':
                depth += 1
            elif char == ')':
                depth -= 1
                if depth == 0:
                    return content[open_index + 1:index]
        return None

    def _mask_python_noncode(
        self, content: str, file_path: str, fill: str = ' '
    ) -> str:
        """把 Python 注释与字符串字面量替换为空白，保留代码结构。

        注释或文档字符串里的示例调用会被正则误判为真实实例化，先在扫描前屏蔽。
        非 Python 文件或无法 tokenize 时原样返回。

        fill 用于字符串字面量的填充字符。调用点提取需要把字符串实参保留为一个
        参数（例如 `connect('localhost')`），此时传 fill='x'，否则位置参数会
        被抹掉而错报缺少参数。
        """
        if Path(file_path).suffix not in {'.py', '.pyw', '.pyi'} or not content:
            return content
        import io
        import tokenize

        try:
            tokens = list(tokenize.generate_tokens(io.StringIO(content).readline))
        except (tokenize.TokenError, IndentationError, SyntaxError, ValueError):
            return content

        grid = [list(line) for line in content.splitlines(keepends=True)]
        for tok in tokens:
            if tok.type not in (tokenize.COMMENT, tokenize.STRING):
                continue
            replacement = fill if tok.type == tokenize.STRING else ' '
            (start_row, start_col), (end_row, end_col) = tok.start, tok.end
            for row in range(start_row, end_row + 1):
                if row - 1 >= len(grid):
                    continue
                line = grid[row - 1]
                begin = start_col if row == start_row else 0
                stop = end_col if row == end_row else len(line)
                for col in range(begin, min(stop, len(line))):
                    if line[col] != '\n':
                        line[col] = replacement
        return ''.join(''.join(line) for line in grid)

    def _extract_model_definitions(self, files: dict[str, str]) -> dict[str, dict]:
        """提取模型定义"""
        models = {}
        supported_extensions = self.language_adapter.extensions if self.language_adapter else {'.py'}

        for file_path, content in files.items():
            if Path(file_path).suffix not in supported_extensions:
                continue

            # Pydantic 模型
            pattern = r'class\s+(\w+)\s*\(BaseModel\):([\s\S]*?)(?=class|\Z)'
            for match in re.finditer(pattern, content):
                model_name = match.group(1)
                model_body = match.group(2)
                fields = re.findall(r'(\w+)\s*:', model_body)
                models[model_name] = {
                    'fields': fields,
                    'file': file_path,
                    'type': 'pydantic'
                }

            # SQLAlchemy 模型（Base 需为独立标识符，排除 BaseModel）
            pattern = (
                r'class\s+(\w+)\s*\((?![^)]*BaseModel)[^)]*\bBase\b[^)]*\):'
                r'([\s\S]*?)(?=class|\Z)'
            )
            for match in re.finditer(pattern, content):
                model_name = match.group(1)
                model_body = match.group(2)
                fields = re.findall(r'(\w+)\s*=\s*(?:\w+\.)?Column', model_body)
                if not fields:
                    # 基类名含 Base 但无 Column 字段，说明是别的模型基类
                    continue
                models[model_name] = {
                    'fields': fields,
                    'file': file_path,
                    'type': 'sqlalchemy'
                }

        return models

    async def validate_and_fix(
        self,
        generated_files: dict[str, str],
        architecture: dict[str, Any],
        fix_model: str | None = None
    ) -> tuple[dict[str, str], list[dict[str, str]]]:
        """
        验证并修复跨文件一致性问题

        Args:
            generated_files: {文件路径: 文件内容}
            architecture: 架构设计
            fix_model: 用于修复的模型（可选）

        Returns:
            (修复后的文件, 问题列表)
        """
        # 验证
        issues = await self.validate_cross_file_consistency(generated_files, architecture)

        if not issues:
            return generated_files, []

        logger.info(f"发现 {len(issues)} 个跨文件一致性问题")

        # 自动生成缺失的模块文件
        missing_modules = self._find_missing_modules(issues)
        if missing_modules:
            generated_files = await self._generate_missing_modules(
                generated_files, missing_modules, architecture, fix_model
            )
            # 重新验证
            issues = await self.validate_cross_file_consistency(generated_files, architecture)

        # 如果没有指定修复模型，只返回问题
        if not fix_model:
            return generated_files, issues

        selected = select_llm_fix_issues(issues)
        if not selected:
            return generated_files, issues
        if len(selected) < len(issues):
            logger.warning(
                "跨文件问题 %s 条，仅将 %s 条交给 LLM 修复",
                len(issues),
                len(selected),
            )
        try:
            fixed_files = await self._fix_with_llm(generated_files, selected, fix_model)
        except Exception as exc:
            if is_review_timeout(exc):
                logger.warning("跨文件审查超时")
            raise

        return fixed_files, issues

    def _find_missing_modules(self, issues: list[dict[str, str]]) -> list[str]:
        """从问题列表中找出缺失的模块"""
        missing = set()

        for issue in issues:
            issue_type = issue.get("type", "")
            message = issue.get("message", "")

            # 查找导入错误
            if issue_type == "import_error":
                match = re.search(r"导入的模块不存在:\s*(\S+)", message)
                if match:
                    module = match.group(1)
                    missing.add(module)

            # 查找缺失的模块定义
            if issue_type == "symbol_not_defined":
                match = re.search(r"在源模块\s+(\S+)\s+中未定义", message)
                if match:
                    module = match.group(1)
                    # 转换文件路径为模块路径（移除扩展名）
                    if self.language_adapter:
                        for ext in self.language_adapter.extensions:
                            module = module.replace(ext, '')
                    else:
                        module = module.replace('.py', '')
                    module = module.replace('/', '.')
                    missing.add(module)

        return list(missing)

    async def _generate_missing_modules(
        self,
        files: dict[str, str],
        missing_modules: list[str],
        architecture: dict[str, Any],
        model: str | None = None
    ) -> dict[str, str]:
        """生成缺失的模块文件"""
        extensions = self.language_adapter.extensions if self.language_adapter else {'.py'}
        default_ext = next(iter(extensions)) if extensions else '.py'
        missing: list[tuple[str, str]] = []
        for module in missing_modules:
            file_path = module.replace('.', '/') + default_ext
            if file_path not in files:
                missing.append((module, file_path))
        if not missing:
            return files
        if not model:
            raise RuntimeError(
                "missing modules were not generated: "
                + ", ".join(path for _, path in missing)
            )

        language = architecture.get("language") or "python"
        planned_files = [
            item.get("path", "")
            for item in architecture.get("file_plan", [])
            if isinstance(item, dict) and item.get("path")
        ]
        generated = dict(files)
        failed: list[str] = []

        for module, file_path in missing:
            leaf = module.rsplit(".", 1)[-1]
            referencing_files = [
                path for path, content in generated.items()
                if re.search(
                    rf"(?:from|import)\s+{re.escape(module)}(?:\s|\.|$)",
                    content,
                )
                or re.search(
                    rf"from\s+\.+\s*import\s+.*\b{re.escape(leaf)}\b",
                    content,
                )
            ]
            references = self._format_referencing_files(
                generated, referencing_files
            )
            prompt = f"""你是资深{language}工程师。项目中缺少模块 `{module}`，但其他文件已经引用它。

项目规划文件：
{json.dumps(planned_files, ensure_ascii=False)}

引用该模块的文件：
{references or "（未找到直接引用文件，请根据项目规划实现）"}

请生成缺失文件 `{file_path}` 的完整代码，要求：
1. 实现引用方需要的接口
2. 与项目现有代码风格和技术栈一致
3. 只输出代码，不要解释
"""
            try:
                response = await asyncio.wait_for(
                    call_llm(
                        model=model,
                        prompt=prompt,
                        stream=False,
                        max_tokens=8192,
                        api_key_token=self.api_key_token,
                    ),
                    timeout=self.LLM_FIX_TIMEOUT_SECONDS,
                )
                content = (
                    response.get("choices", [{}])[0]
                    .get("message", {})
                    .get("content", "")
                )
                accepted = self._accept_llm_fix(file_path, content, "")
                if accepted:
                    generated[file_path] = accepted
                    logger.info("已生成缺失模块: %s", file_path)
                else:
                    failed.append(file_path)
            except Exception as exc:
                if is_review_timeout(exc):
                    logger.warning("生成缺失模块超时: %s", file_path)
                else:
                    logger.error("生成缺失模块失败: %s - %s", file_path, exc)
                failed.append(file_path)

        if failed:
            raise RuntimeError(
                "missing modules were not generated: " + ", ".join(failed)
            )
        return generated

    def _format_referencing_files(self, files: dict[str, str], referencing_files: list[str]) -> str:
        """格式化引用文件的内容"""
        parts = []
        for file_path in referencing_files:
            content = files.get(file_path, '')
            # 只取前 20 行
            lines = content.split('\n')[:20]
            parts.append(f"--- {file_path} ---\n" + '\n'.join(lines))
        return '\n\n'.join(parts)

    async def _fix_with_llm(
        self,
        files: dict[str, str],
        issues: list[dict[str, str]],
        model: str,
        batch_size: int = 5
    ) -> dict[str, str]:
        """
        使用 LLM 修复问题（批量修复）

        Args:
            files: {文件路径: 文件内容}
            issues: 问题列表
            model: 修复模型
            batch_size: 每批修复的文件数量
        """

        # 按文件分组问题
        issues_by_file = {}
        for issue in issues:
            file_path = issue['file']
            if file_path not in issues_by_file:
                issues_by_file[file_path] = []
            issues_by_file[file_path].append(issue)

        fixed_files = dict(files)

        # 批量修复文件
        file_paths = list(issues_by_file.keys())
        for i in range(0, len(file_paths), batch_size):
            batch_paths = file_paths[i:i+batch_size]
            batch_files = {}

            for file_path in batch_paths:
                if file_path not in fixed_files:
                    continue
                batch_files[file_path] = {
                    "content": fixed_files[file_path],
                    "issues": issues_by_file[file_path]
                }

            if not batch_files:
                continue

            # 构建批量修复提示
            files_desc = []
            for file_path, info in batch_files.items():
                files_desc.append(f"""文件: {file_path}
问题: {json.dumps(info['issues'], ensure_ascii=False)}
代码:
```
{info['content']}
```""")

            prompt = f"""请修复以下文件中的问题。每个文件独立修复，输出格式为：
===文件路径===
修复后的完整代码
===END===

{chr(10).join(files_desc)}

请按上述格式输出所有修复后的文件代码。"""

            try:
                response = await asyncio.wait_for(
                    call_llm(
                        model=model,
                        prompt=prompt,
                        stream=False,
                        max_tokens=16384,  # 增加 token 限制以支持批量修复
                        api_key_token=self.api_key_token,
                    ),
                    timeout=self.LLM_FIX_TIMEOUT_SECONDS,
                )

                content = response.get("choices", [{}])[0].get("message", {}).get("content", "")
                if content:
                    # 解析批量修复结果
                    fixed_batch = self._parse_batch_fix_result(content, batch_paths)
                    for file_path, fixed_content in fixed_batch.items():
                        accepted = self._accept_llm_fix(
                            file_path, fixed_content, fixed_files.get(file_path, "")
                        )
                        if accepted:
                            fixed_files[file_path] = accepted
                            logger.info(f"已修复文件: {file_path}")
            except TimeoutError:
                logger.warning("跨文件修复超时，保留原文件")
                return fixed_files
            except Exception as e:
                if is_review_timeout(e):
                    logger.warning("跨文件审查超时，跳过剩余 LLM 修复")
                    raise
                logger.error(f"批量修复失败: {e}")
                # 回退到单文件修复
                for file_path in batch_paths:
                    if file_path not in fixed_files:
                        continue
                    try:
                        current_content = fixed_files[file_path]
                        file_issues = issues_by_file[file_path]
                        prompt = f"""请修复以下代码中的问题：

文件路径: {file_path}

当前代码:
```
{current_content}
```

问题列表:
{json.dumps(file_issues, ensure_ascii=False, indent=2)}

请输出修复后的完整代码，只输出代码，不要解释。"""

                        response = await asyncio.wait_for(
                            call_llm(
                                model=model,
                                prompt=prompt,
                                stream=False,
                                max_tokens=8192,
                                api_key_token=self.api_key_token,
                            ),
                            timeout=self.LLM_FIX_TIMEOUT_SECONDS,
                        )

                        fixed_content = response.get("choices", [{}])[0].get("message", {}).get("content", "")
                        if fixed_content:
                            accepted = self._accept_llm_fix(
                                file_path, fixed_content, current_content
                            )
                            if accepted:
                                fixed_files[file_path] = accepted
                                logger.info(f"已修复文件（单文件回退）: {file_path}")
                    except TimeoutError:
                        logger.warning("跨文件修复超时，保留原文件")
                        return fixed_files
                    except Exception as e2:
                        if is_review_timeout(e2):
                            logger.warning("跨文件审查超时，跳过剩余 LLM 修复")
                            raise
                        logger.error(f"修复文件 {file_path} 失败: {e2}")

        return fixed_files

    def _parse_batch_fix_result(self, content: str, expected_files: list[str]) -> dict[str, str]:
        """解析批量修复结果"""

        result = {}
        # 匹配 ===文件路径=== ... ===END=== 格式
        pattern = r'===([\w./]+)===\s*\n(.*?)(?====END===|$)'
        matches = re.findall(pattern, content, re.DOTALL)

        for file_path, code in matches:
            file_path = file_path.strip()
            if file_path in expected_files:
                # 清理代码块标记
                code = self._clean_code_block(code)
                result[file_path] = code

        # 只有完全没有分隔标记时才把整段内容当作单文件结果。若响应含标记
        # 但都不属于期望文件，整段内容并不是该文件的代码，不能写入。
        if not result and len(expected_files) == 1 and '===' not in content:
            code = self._clean_code_block(content)
            result[expected_files[0]] = code

        return result

    def _clean_code_block(self, content: str) -> str:
        from app.agent.utils import clean_code_block

        cleaned = clean_code_block(content)
        cleaned = re.sub(r'===文件路径===\s*\n.*?===END===\s*\n?', '', cleaned, flags=re.DOTALL)
        cleaned = re.sub(r'^修复后的完整代码\s*\n?', '', cleaned, flags=re.MULTILINE)
        return cleaned.strip()

    def _accept_llm_fix(self, file_path: str, candidate: str, original: str) -> str | None:
        """Keep original file when the LLM fix is thinking text or invalid source."""
        from app.agent.utils import strip_leading_file_label

        cleaned = self._clean_code_block(candidate or "")
        cleaned = strip_leading_file_label(cleaned, file_path)
        if not cleaned:
            logger.warning("拒绝覆盖 %s：修复结果为空", file_path)
            return None
        leading = cleaned.lstrip()
        if leading.startswith(("<think>", "<thinking>")):
            logger.warning("拒绝覆盖 %s：修复结果含思考标签", file_path)
            return None
        if file_path.endswith(".py"):
            try:
                ast.parse(cleaned)
            except SyntaxError:
                logger.warning("拒绝覆盖 %s：修复结果无法解析为 Python", file_path)
                return None
        return cleaned
