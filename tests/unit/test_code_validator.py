import pytest
import asyncio
from pathlib import Path
import tempfile
import os

class TestCodeValidator:
    @pytest.fixture
    def validator(self):
        from app.agent.code_validator import CodeValidator
        with tempfile.TemporaryDirectory() as tmpdir:
            yield CodeValidator(Path(tmpdir))
    
    def test_compute_content_hash(self):
        from app.agent.code_validator import CodeValidator
        content1 = "test content"
        content2 = "test content"
        content3 = "different content"
        
        hash1 = CodeValidator._compute_content_hash(content1)
        hash2 = CodeValidator._compute_content_hash(content2)
        hash3 = CodeValidator._compute_content_hash(content3)
        
        assert hash1 == hash2
        assert hash1 != hash3
        assert len(hash1) == 16
    
    def test_cache_validation(self, validator):
        content = "print('hello')"
        result = {"is_valid": True, "syntax_errors": []}
        
        with tempfile.NamedTemporaryFile(mode='w', suffix='.py', delete=False) as f:
            f.write(content)
            f.flush()
            file_path = Path(f.name)
        
        try:
            validator.cache_validation(file_path, result)
            cached = validator.get_cached_validation(file_path)
            assert cached is not None
            assert cached["is_valid"] is True
        finally:
            os.unlink(file_path)
    
    def test_get_cache_stats(self, validator):
        stats = validator.get_cache_stats()
        assert "entries" in stats
        assert "size_bytes" in stats
        assert "hit_rate" in stats

    @pytest.mark.asyncio
    async def test_single_file_validation_resolves_sibling_generated_module(self, validator):
        project_path = validator.project_path
        (project_path / "todo.py").write_text("VALUE = 1\n", encoding="utf-8")
        candidate = project_path / ".temp_main.py"
        candidate.write_text("from todo import VALUE\n", encoding="utf-8")

        result = await validator.validate_single_file(candidate)

        assert result["is_valid"] is True

    @pytest.mark.asyncio
    async def test_validate_imports_skips_relative_imports(self, tmp_path):
        from app.agent.code_validator import CodeValidator
        validator = CodeValidator(tmp_path)
        target = tmp_path / "services.py"
        target.write_text(
            "from .models import Item\nfrom ..shared import util\n\nVALUE = 1\n",
            encoding="utf-8",
        )

        ok, errors = await validator.validate_imports(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_validate_imports_ignores_docstring_examples(self, tmp_path):
        from app.agent.code_validator import CodeValidator
        validator = CodeValidator(tmp_path)
        target = tmp_path / "docs.py"
        target.write_text(
            '"""\nUsage:\n    import def_not_installed_lib\n    from other_missing import x\n"""\n'
            "\nVALUE = 1\n",
            encoding="utf-8",
        )

        ok, errors = await validator.validate_imports(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_validate_imports_still_flags_missing_module(self, tmp_path):
        from app.agent.code_validator import CodeValidator
        validator = CodeValidator(tmp_path)
        target = tmp_path / "bad.py"
        target.write_text("import definitely_not_installed_lib_xyz\n", encoding="utf-8")

        ok, errors = await validator.validate_imports(target)

        assert ok is False
        assert any("definitely_not_installed_lib_xyz" in err for err in errors)

    @pytest.mark.asyncio
    async def test_runtime_imports_ignore_environment_errors(self, tmp_path):
        from app.agent.code_validator import CodeValidator
        validator = CodeValidator(tmp_path)
        target = tmp_path / "env_required.py"
        target.write_text(
            'import os\n\nDB_URL = os.environ["AGENT_TEST_MISSING_ENV"]\n',
            encoding="utf-8",
        )

        ok, errors = await validator.validate_runtime_imports(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_api_compatibility_allows_app_level_exception_handler(self, tmp_path):
        from app.agent.code_validator import CodeValidator
        validator = CodeValidator(tmp_path)
        target = tmp_path / "main.py"
        target.write_text(
            "from fastapi import APIRouter, FastAPI\n\n"
            "router = APIRouter()\n"
            "app = FastAPI()\n\n"
            "@app.exception_handler(Exception)\n"
            "async def handler(request, exc):\n    return None\n",
            encoding="utf-8",
        )

        ok, errors = await validator.validate_api_compatibility(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_api_compatibility_flags_router_exception_handler(self, tmp_path):
        from app.agent.code_validator import CodeValidator
        validator = CodeValidator(tmp_path)
        target = tmp_path / "routes.py"
        target.write_text(
            "from fastapi import APIRouter\n\nrouter = APIRouter()\nrouter.exception_handler(Exception)\n",
            encoding="utf-8",
        )

        ok, errors = await validator.validate_api_compatibility(target)

        assert ok is False
        assert any("exception_handler" in err for err in errors)

    @pytest.mark.asyncio
    async def test_api_compatibility_allows_fastapi_top_level_middleware_exports(self, tmp_path):
        """fastapi 顶层再导出的 CORSMiddleware 等是合法写法，不能被子串匹配误判。"""
        from app.agent.code_validator import CodeValidator
        validator = CodeValidator(tmp_path)
        target = tmp_path / "main.py"
        target.write_text(
            "from fastapi import FastAPI, CORSMiddleware\n\napp = FastAPI()\n"
            "app.add_middleware(CORSMiddleware, allow_origins=['*'])\n",
            encoding="utf-8",
        )

        ok, errors = await validator.validate_api_compatibility(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_api_compatibility_still_flags_fastapi_middleware_base_import(self, tmp_path):
        from app.agent.code_validator import CodeValidator
        validator = CodeValidator(tmp_path)
        target = tmp_path / "main.py"
        target.write_text("from fastapi import Middleware\n", encoding="utf-8")

        ok, errors = await validator.validate_api_compatibility(target)

        assert ok is False
        assert any("Middleware" in err for err in errors)

    @pytest.mark.asyncio
    async def test_css_braces_inside_strings_and_comments_are_ignored(self, tmp_path):
        from app.agent.code_validator import CodeValidator
        validator = CodeValidator(tmp_path)
        target = tmp_path / "styles.css"
        target.write_text(
            '/* } */\nbody::after {\n  content: "}";\n}\n',
            encoding="utf-8",
        )

        ok, errors = await validator.validate_css_syntax(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_css_unbalanced_braces_still_flagged(self, tmp_path):
        from app.agent.code_validator import CodeValidator
        validator = CodeValidator(tmp_path)
        target = tmp_path / "broken.css"
        target.write_text("body {\n  margin: 0;\n", encoding="utf-8")

        ok, errors = await validator.validate_css_syntax(target)

        assert ok is False
        assert any("大括号不匹配" in err for err in errors)

    @pytest.mark.asyncio
    async def test_js_syntax_signal_kill_is_not_a_syntax_error(self, tmp_path, monkeypatch):
        """node 被信号终止（如 OOM，返回码为负）属环境异常，不能判为语法错误。"""
        import asyncio

        from app.agent.code_validator import CodeValidator

        class _Proc:
            returncode = -9

            async def communicate(self):
                return (b"", b"")

        async def fake_exec(*args, **kwargs):
            return _Proc()

        monkeypatch.setattr(asyncio, "create_subprocess_exec", fake_exec)
        target = tmp_path / "app.js"
        target.write_text("export class App {}\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_js_syntax(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_js_syntax_real_error_still_flagged(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "broken.js"
        target.write_text("const x = ;\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_js_syntax(target)

        assert ok is False
        assert errors

    @pytest.mark.asyncio
    async def test_runtime_imports_survive_shadowing_module_name(self, tmp_path):
        """生成项目与 Agent 自身包同名（app/）时不能解析到 Agent 自己的代码。"""
        import sys
        from app.agent.code_validator import CodeValidator

        (tmp_path / "app").mkdir()
        (tmp_path / "app" / "__init__.py").write_text(
            "from .factory import create_app\n", encoding="utf-8"
        )
        (tmp_path / "app" / "factory.py").write_text(
            "def create_app():\n    return None\n", encoding="utf-8"
        )
        target = tmp_path / "main.py"
        target.write_text("from app import create_app\n\napp = create_app()\n", encoding="utf-8")

        Validator = CodeValidator
        validator = Validator(tmp_path)
        backend_app = sys.modules.get("app")
        assert backend_app is not None, "Agent 自身 app 包应在 sys.modules 中"

        ok, errors = await validator.validate_runtime_imports(target)

        assert ok is True, errors
        assert sys.modules["app"] is backend_app


class TestRuntimeImportStaticAnalysis:
    """CV2: 运行时导入校验不得执行被校验代码。"""

    @pytest.mark.asyncio
    async def test_module_level_code_is_not_executed(self, tmp_path, monkeypatch):
        """被校验文件的模块级副作用不能发生。"""
        from app.agent.code_validator import CodeValidator

        marker = tmp_path / "EXECUTED"
        target = tmp_path / "side_effect.py"
        target.write_text(
            "from pathlib import Path\n"
            f"Path({str(marker)!r}).write_text('boom')\n",
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_runtime_imports(target)

        assert ok is True, errors
        assert not marker.exists()

    @pytest.mark.asyncio
    async def test_blocking_module_level_code_does_not_hang(self, tmp_path):
        """模块级阻塞代码不能占住事件循环。"""
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "slow.py"
        target.write_text("import time\n\ntime.sleep(300)\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_runtime_imports(target)

        assert ok is True, errors

    @pytest.mark.asyncio
    async def test_missing_project_symbol_is_flagged(self, tmp_path):
        """`from app import nope` 曾由 exec 的 ImportError 捕获，静态检查须保持一致。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "app").mkdir()
        (tmp_path / "app" / "__init__.py").write_text(
            "from .factory import create_app\n", encoding="utf-8"
        )
        (tmp_path / "app" / "factory.py").write_text(
            "def create_app():\n    return None\n", encoding="utf-8"
        )
        target = tmp_path / "main.py"
        target.write_text("from app import nope\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_runtime_imports(target)

        assert ok is False
        assert any("nope" in err for err in errors)

    @pytest.mark.asyncio
    async def test_relative_import_is_not_a_runtime_error(self, tmp_path):
        """相对导入在单文件校验时缺包上下文，不能报运行时导入失败。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "app").mkdir()
        (tmp_path / "app" / "__init__.py").write_text('"""pkg"""\n', encoding="utf-8")
        (tmp_path / "app" / "base.py").write_text("X = 1\n", encoding="utf-8")
        target = tmp_path / "app" / "factory.py"
        target.write_text("from .base import X\n\ndef create_app():\n    return X\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_runtime_imports(target)

        assert ok is True, errors

    @pytest.mark.asyncio
    async def test_global_import_state_is_untouched(self, tmp_path):
        """并发校验下不得改写 sys.path/sys.modules。"""
        import sys
        from app.agent.code_validator import CodeValidator

        (tmp_path / "app").mkdir()
        (tmp_path / "app" / "__init__.py").write_text('"""pkg"""\n', encoding="utf-8")
        target = tmp_path / "main.py"
        target.write_text(
            "import os\nfrom app import __doc__\n", encoding="utf-8"
        )
        path_before = list(sys.path)
        modules_before = set(sys.modules)

        ok, errors = await CodeValidator(tmp_path).validate_runtime_imports(target)

        assert ok is True, errors
        assert sys.path == path_before
        assert set(sys.modules) == modules_before

    @pytest.mark.asyncio
    async def test_requirements_skip_manifest_for_non_python_project(self, tmp_path):
        """纯前端工程没有 requirements.txt 不算缺陷。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "package.json").write_text('{"name": "demo"}\n', encoding="utf-8")
        (tmp_path / "src").mkdir()
        (tmp_path / "src" / "index.js").write_text("export default 1;\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_requirements()

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_requirements_missing_manifest_still_flagged_for_python_project(self, tmp_path):
        """导入了第三方包的 Python 工程仍必须提供依赖清单。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "main.py").write_text("import fastapi\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_requirements()

        assert ok is False
        assert any("缺少 requirements.txt" in err for err in errors)
        assert any("fastapi" in err for err in errors)

    @pytest.mark.asyncio
    async def test_requirements_skip_manifest_for_stdlib_only_script(self, tmp_path):
        """只用标准库的单文件脚本没有依赖清单不算缺陷。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "hello.py").write_text(
            'import json\n\ndef main():\n    print(json.dumps({"hello": "world"}))\n',
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_requirements()

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_requirements_skip_manifest_for_project_local_imports(self, tmp_path):
        """只导入项目内模块时同样不需要依赖清单。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "app").mkdir()
        (tmp_path / "app" / "__init__.py").write_text("", encoding="utf-8")
        (tmp_path / "app" / "main.py").write_text("from app import models\n", encoding="utf-8")
        (tmp_path / "app" / "models.py").write_text("x = 1\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_requirements()

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_requirements_uninstalled_package_is_environment_not_defect(self, tmp_path):
        """依赖清单里的包在当前环境未安装，不能判为生成代码无效。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "main.py").write_text("x = 1\n", encoding="utf-8")
        (tmp_path / "requirements.txt").write_text(
            "definitely_not_installed_pkg_xyz\n", encoding="utf-8"
        )

        ok, errors = await CodeValidator(tmp_path).validate_requirements()

        assert ok is True

    @pytest.mark.asyncio
    async def test_cross_file_accepts_alias_and_reexport_imports(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        (tmp_path / "utils.py").write_text(
            "def helper():\n    return 1\n\n\nclass Thing:\n    pass\n", encoding="utf-8"
        )
        (tmp_path / "config.py").write_text(
            "from .base import settings\n", encoding="utf-8"
        )
        (tmp_path / "app").mkdir()
        (tmp_path / "app" / "__init__.py").write_text(
            "from .factory import create_app\n", encoding="utf-8"
        )
        (tmp_path / "app" / "factory.py").write_text(
            "def create_app():\n    return None\n", encoding="utf-8"
        )
        (tmp_path / "main.py").write_text(
            "from utils import helper as h\n"
            "from utils import (helper,\n                   Thing)\n"
            "from config import settings\n"
            "from app import create_app\n"
            "from app.factory import create_app as factory\n",
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is True, errors

    @pytest.mark.asyncio
    async def test_cross_file_still_flags_missing_symbol(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        (tmp_path / "app").mkdir()
        (tmp_path / "app" / "__init__.py").write_text(
            "from .factory import create_app\n", encoding="utf-8"
        )
        (tmp_path / "app" / "factory.py").write_text(
            "def create_app():\n    return None\n", encoding="utf-8"
        )
        (tmp_path / "main.py").write_text("from app import nope\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is False
        assert any("nope" in err for err in errors)

    @pytest.mark.asyncio
    async def test_cross_file_accepts_annotated_module_constants(self, tmp_path):
        """`SECRET_KEY: str = "x"` 是模块级导出，不能被当成未导出符号。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "config.py").write_text(
            'SECRET_KEY: str = "x"\nTIMEOUT: int = 30\n', encoding="utf-8"
        )
        (tmp_path / "main.py").write_text(
            "from config import SECRET_KEY, TIMEOUT\n", encoding="utf-8"
        )

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is True, errors

    @pytest.mark.asyncio
    async def test_cross_file_accepts_definitions_inside_module_level_try_and_if(self, tmp_path):
        """模块级 try/except 与 if 分支里的导入/赋值同样对外可见。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "compat.py").write_text(
            "try:\n    from ujson import loads\nexcept ImportError:\n    from json import loads\n",
            encoding="utf-8",
        )
        (tmp_path / "flags.py").write_text(
            "DEBUG = True\nif DEBUG:\n    LEVEL = 'debug'\nelse:\n    LEVEL = 'info'\n",
            encoding="utf-8",
        )
        (tmp_path / "locked.py").write_text(
            "with open(__file__) as handle:\n    LOCK_NAME = 'x'\n", encoding="utf-8"
        )
        (tmp_path / "main.py").write_text(
            "from compat import loads\nfrom flags import LEVEL\nfrom locked import LOCK_NAME\n",
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is True, errors

    @pytest.mark.asyncio
    async def test_cross_file_does_not_treat_locals_as_exports(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        (tmp_path / "utils.py").write_text(
            "def build():\n    helper = 1\n    return helper\n", encoding="utf-8"
        )
        (tmp_path / "main.py").write_text("from utils import helper\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is False
        assert any("helper" in err for err in errors)

    @pytest.mark.asyncio
    async def test_cross_file_accepts_subpackage_import(self, tmp_path):
        """`from pkg import subpkg` 应解析到 subpkg/__init__.py，而非只找 subpkg.py。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "app" / "routers" / "users").mkdir(parents=True)
        (tmp_path / "app" / "__init__.py").write_text('"""pkg"""\n', encoding="utf-8")
        (tmp_path / "app" / "routers" / "__init__.py").write_text('"""pkg"""\n', encoding="utf-8")
        (tmp_path / "app" / "routers" / "users" / "__init__.py").write_text(
            "from .router import router\n", encoding="utf-8"
        )
        (tmp_path / "app" / "routers" / "users" / "router.py").write_text(
            "router = object()\n", encoding="utf-8"
        )
        (tmp_path / "main.py").write_text(
            "from app.routers import users\nfrom app import routers\n", encoding="utf-8"
        )

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is True, errors

    @pytest.mark.asyncio
    async def test_cross_file_flags_missing_module_attribute(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        (tmp_path / 'hello.py').write_text('print("Hello World")\n', encoding='utf-8')
        (tmp_path / 'test_hello.py').write_text(
            "import hello\n\n"
            "def test_hello_output(tmp_path, monkeypatch):\n"
            "    monkeypatch.setattr(hello, '_get_storage_path', lambda: str(tmp_path))\n"
            "    hello.main()\n",
            encoding='utf-8',
        )

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is False
        assert any('main' in error for error in errors)

    @pytest.mark.asyncio
    async def test_cross_file_accepts_defined_module_attribute(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        (tmp_path / 'hello.py').write_text(
            "CONFIG = {}\n\ndef main():\n    return CONFIG\n", encoding='utf-8'
        )
        (tmp_path / 'test_hello.py').write_text(
            "import hello\n\ndef test_output():\n    hello.main()\n    hello.CONFIG\n",
            encoding='utf-8',
        )

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is True, errors

    @pytest.mark.asyncio
    async def test_cross_file_flags_module_used_without_import(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        (tmp_path / "src").mkdir()
        (tmp_path / "src" / "__init__.py").write_text("", encoding="utf-8")
        (tmp_path / "src" / "hello.py").write_text(
            "def main():\n    return 1\n", encoding="utf-8"
        )
        (tmp_path / "test_hello.py").write_text(
            "from src.hello import main\n\n"
            "def test_main():\n"
            "    src.hello.main()\n",
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is False
        assert any("未导入的模块 'src'" in error for error in errors)

    @pytest.mark.asyncio
    async def test_cross_file_ignores_leading_file_label_line(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        (tmp_path / "hello.py").write_text(
            'print("Hello World")\n', encoding="utf-8"
        )
        (tmp_path / "test_hello.py").write_text(
            "test_hello.py\n"
            "import hello\n\n"
            "def test_output():\n"
            "    hello.missing()\n",
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is False
        # 首行标签被剥离，不应报「未导入的模块 'test_hello'」
        assert all("未导入的模块" not in error for error in errors)
        assert any("'missing'" in error for error in errors)

    @pytest.mark.asyncio
    async def test_cross_file_still_flags_missing_subpackage(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        (tmp_path / "app" / "routers").mkdir(parents=True)
        (tmp_path / "app" / "__init__.py").write_text('"""pkg"""\n', encoding="utf-8")
        (tmp_path / "app" / "routers" / "__init__.py").write_text('"""pkg"""\n', encoding="utf-8")
        (tmp_path / "main.py").write_text(
            "from app.routers import nonexistent\n", encoding="utf-8"
        )

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is False
        assert any("nonexistent" in err for err in errors)

    @pytest.mark.asyncio
    async def test_uninstalled_third_party_import_is_not_a_code_defect(self, tmp_path):
        """环境未安装的第三方包不代表生成代码有缺陷，不应判为无效。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "requirements.txt").write_text("fastapi\n", encoding="utf-8")
        target = tmp_path / "main.py"
        target.write_text(
            "import definitely_not_installed_lib_xyz\n\n\ndef run():\n    return 1\n",
            encoding="utf-8",
        )

        result = await CodeValidator(tmp_path).validate_single_file(target)

        assert result["is_valid"] is True
        # 缺包信息仍作为诊断保留
        assert any("definitely_not_installed_lib_xyz" in err for err in result["import_errors"])

    def test_src_layout_namespace_package_is_not_third_party(self, tmp_path):
        """`src/` 布局没有 __init__.py 也是本地命名空间包，不算第三方依赖。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "src").mkdir()
        (tmp_path / "src" / "greeting.py").write_text(
            "def greet(name):\n    return f'Hello, {name}'\n", encoding="utf-8"
        )
        (tmp_path / "main.py").write_text(
            "import fastapi\nfrom src.greeting import greet\n\nprint(greet('World'))\n",
            encoding="utf-8",
        )

        assert CodeValidator(tmp_path)._python_third_party_imports() == ["fastapi"]

    @pytest.mark.asyncio
    async def test_missing_project_module_is_still_a_defect(self, tmp_path):
        """项目内模块缺失才是代码缺陷，仍需判为无效。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "requirements.txt").write_text("fastapi\n", encoding="utf-8")
        (tmp_path / "app").mkdir()
        (tmp_path / "app" / "__init__.py").write_text('"""pkg"""\n', encoding="utf-8")
        target = tmp_path / "main.py"
        target.write_text(
            "from app.missing import X\n\n\ndef run():\n    return 1\n", encoding="utf-8"
        )

        result = await CodeValidator(tmp_path).validate_single_file(target)

        assert result["is_valid"] is False
        assert any("运行时导入失败" in err for err in result["runtime_errors"])

    @pytest.mark.asyncio
    async def test_full_validation_ignores_environment_missing_packages(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        (tmp_path / "requirements.txt").write_text("fastapi\n", encoding="utf-8")
        (tmp_path / "main.py").write_text(
            "import definitely_not_installed_lib_xyz\n\n\ndef run():\n    return 1\n",
            encoding="utf-8",
        )

        result = await CodeValidator(tmp_path).run_full_validation()

        assert result["is_valid"] is True

    @pytest.mark.asyncio
    async def test_full_validation_exposes_failure_categories(self, tmp_path):
        """失败原因必须出现在具名类别里，供上层汇总后推送。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "requirements.txt").write_text("fastapi\n", encoding="utf-8")
        (tmp_path / "main.py").write_text("def run(\n", encoding="utf-8")

        result = await CodeValidator(tmp_path).run_full_validation()

        assert result["is_valid"] is False
        for key in (
            "syntax_errors",
            "dependency_errors",
            "api_errors",
            "runtime_errors",
            "frontend_errors",
            "cross_file_errors",
        ):
            assert key in result
        assert result["syntax_errors"]


class TestHtmlCssStructureGate:
    @pytest.mark.asyncio
    async def test_html5_optional_closing_tags_are_accepted(self, tmp_path):
        """HTML5 允许省略 </head>/</body>，文档以 </html> 结束即合法。"""
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "index.html"
        target.write_text(
            '<!DOCTYPE html>\n<html lang="en">\n<head>\n  <title>x</title>\n'
            "<body>\n  <p>hi</p>\n</html>\n",
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_html_structure(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_html_fragment_without_root_tags_is_accepted(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "partial.html"
        target.write_text('<div class="card">\n  <span>hi</span>\n</div>\n', encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_html_structure(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_script_tag_text_inside_string_is_not_a_tag(self, tmp_path):
        """JS 字符串里的 "<script ...>" 不是标签，不能据它判 script 未闭合。"""
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "page.html"
        target.write_text(
            '<html><head></head><body><script>\nconst t = "<script src=x>";\n'
            "</script></body></html>\n",
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_html_structure(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_truncated_html_is_still_flagged(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "truncated.html"
        target.write_text(
            "<!DOCTYPE html>\n<html>\n<head>\n</head>\n<body>\n  <p>hi</p>\n",
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_html_structure(target)

        assert ok is False
        assert any("</body>" in err for err in errors)

    @pytest.mark.asyncio
    async def test_unclosed_script_is_still_flagged(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "broken.html"
        target.write_text(
            "<html><head></head><body><script>var a=1;</body></html>", encoding="utf-8"
        )

        ok, errors = await CodeValidator(tmp_path).validate_html_structure(target)

        assert ok is False
        assert any("</script>" in err for err in errors)

    @pytest.mark.asyncio
    async def test_structure_tag_inside_script_string_is_not_a_tag(self, tmp_path):
        """片段里 JS 字符串中的 "<body>" 不是标签，不能判为缺少闭合标签。"""
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "fragment.html"
        target.write_text(
            '<script>\nconst t = "<body>";\n</script>\n', encoding="utf-8"
        )

        ok, errors = await CodeValidator(tmp_path).validate_html_structure(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_css_empty_declarations_are_accepted(self, tmp_path):
        """空声明（连续或孤立的分号）在 CSS 中是合法的。"""
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "styles.css"
        target.write_text("a {\n  color: red;;\n}\n", encoding="utf-8")

        ok, errors = await CodeValidator(tmp_path).validate_css_syntax(target)

        assert ok is True
        assert errors == []


class TestCodeValidatorLRU:
    def test_in_memory_store_keeps_tuple_shape(self, tmp_path):
        """校验缓存条目必须是 (result, timestamp) 元组。

        调用方在文件落盘前先用内存内容写缓存，绕开 tuple 约定会让
        `_clear_old_cache` 在 `entry[0]` 处抛 KeyError(0)，把合法文件判为验证失败。
        """
        from app.agent.code_validator import CodeValidator

        validator = CodeValidator(tmp_path)
        result = {"is_valid": True, "syntax_errors": [], "import_errors": []}

        validator.store_validation("app/agent/utils.py:cafebabe", result)

        entry = validator._lru_cache["app/agent/utils.py:cafebabe"]
        assert entry[0] is result
        assert isinstance(entry[1], float)
        # 形状正确时缓存清理不得抛错
        validator._clear_old_cache()

    def test_lru_cache_limit(self):
        from app.agent.code_validator import CodeValidator
        import tempfile
        import os
        
        with tempfile.TemporaryDirectory() as tmpdir:
            validator = CodeValidator(Path(tmpdir))
            validator._max_cache_bytes = 1024 * 1024  # 1MB for testing
            
            for i in range(20):
                content = f"print({i})" * 50
                with tempfile.NamedTemporaryFile(mode='w', suffix='.py', delete=False) as f:
                    f.write(content)
                    f.flush()
                    file_path = Path(f.name)
                
                validator.cache_validation(file_path, {"is_valid": True})
                os.unlink(file_path)
            
            stats = validator.get_cache_stats()
            assert stats["size_bytes"] <= validator._max_cache_bytes * 1.1


class TestCodeValidatorDefectFixes:
    @pytest.mark.asyncio
    async def test_full_validation_second_run_hits_cache(self, tmp_path):
        """全项目校验键是内容 hash 合成串，不能当文件路径打开，否则恒 miss。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "main.py").write_text("VALUE = 1\n", encoding="utf-8")
        validator = CodeValidator(tmp_path)

        first = await validator.run_full_validation()
        second = await validator.run_full_validation()

        assert first["cache_hit"] is False
        assert second["cache_hit"] is True
        assert validator.get_cache_stats()["entries"] >= 1

    @pytest.mark.asyncio
    async def test_full_validation_cache_is_isolated_per_instance(self, tmp_path):
        """CV7：两个项目实例不共享缓存/统计。

        缓存键是文件内容拼接的 hash，不含项目路径——类级共享时，内容相同的两个
        项目会互相命中并返回对方的错误列表；统计也跨实例累加。
        """
        from app.agent.code_validator import CodeValidator

        project_a = tmp_path / "a"
        project_b = tmp_path / "b"
        project_a.mkdir()
        project_b.mkdir()
        for project in (project_a, project_b):
            (project / "main.py").write_text("VALUE = 1\n", encoding="utf-8")

        validator_a = CodeValidator(project_a)
        validator_b = CodeValidator(project_b)

        first_a = await validator_a.run_full_validation()
        first_b = await validator_b.run_full_validation()

        # B 与 A 内容相同，但缓存不共享，B 的首次运行必须是 miss
        assert first_a["cache_hit"] is False
        assert first_b["cache_hit"] is False
        # 统计各自独立：A 的 entries 不计入 B
        assert validator_a.get_cache_stats()["entries"] == 1
        assert validator_b.get_cache_stats()["entries"] == 1

    @pytest.mark.asyncio
    async def test_api_compatibility_accepts_modern_camel_case_token_url(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "security.py"
        target.write_text(
            "from fastapi.security import OAuth2PasswordBearer\n\n"
            'oauth2_scheme = OAuth2PasswordBearer(tokenUrl="token")\n',
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_api_compatibility(target)

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_api_compatibility_flags_legacy_snake_case_token_url(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "security.py"
        target.write_text(
            "from fastapi.security import OAuth2PasswordBearer\n\n"
            'oauth2_scheme = OAuth2PasswordBearer(token_url="token")\n',
            encoding="utf-8",
        )

        ok, errors = await CodeValidator(tmp_path).validate_api_compatibility(target)

        assert ok is False
        assert any("tokenUrl" in err for err in errors)

    def test_pipfile_manifest_does_not_require_third_party_toml(self, tmp_path, monkeypatch):
        """Pipfile 用标准库 tomllib 解析，缺第三方 toml 时不能静默失败。"""
        import sys

        from app.agent.code_validator import CodeValidator

        (tmp_path / "Pipfile").write_text('[packages]\nfastapi = "*"\n', encoding="utf-8")
        # 模拟第三方 toml 未安装：`import toml` 会因此抛 ImportError
        monkeypatch.setitem(sys.modules, "toml", None)

        required = CodeValidator._packages_from_pipfile(tmp_path / "Pipfile")

        assert required == ["fastapi"]

    @pytest.mark.asyncio
    async def test_cross_file_does_not_emit_bogus_frontend_api_errors(self, tmp_path):
        """前端字面量 API 调用与后端路由前缀不同是常态，跨文件校验不应据此报错。"""
        from app.agent.code_validator import CodeValidator

        (tmp_path / "main.py").write_text(
            "def list_users():\n    return []\n",
            encoding="utf-8",
        )
        (tmp_path / "api.js").write_text(
            "export const load = () => fetch('/api/v1/unknown');\n", encoding="utf-8"
        )

        ok, errors = await CodeValidator(tmp_path).validate_cross_file_consistency()

        assert ok is True
        assert errors == []

    @pytest.mark.asyncio
    async def test_pytest_fixture_used_without_parameter_is_invalid(self, tmp_path):
        """capsys 等 fixture 只能通过参数注入，函数体直接引用会 NameError。"""
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "test_hi.py"
        target.write_text(
            "def test_output():\n"
            "    captured = capsys.readouterr()\n"
            "    assert captured.out\n",
            encoding="utf-8",
        )

        result = await CodeValidator(tmp_path).validate_single_file(target)

        assert result["is_valid"] is False
        assert any("capsys" in err for err in result["syntax_errors"])

    @pytest.mark.asyncio
    async def test_pytest_fixture_declared_as_parameter_is_valid(self, tmp_path):
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "test_hi.py"
        target.write_text(
            "def test_output(capsys):\n"
            "    captured = capsys.readouterr()\n"
            "    assert captured.out\n",
            encoding="utf-8",
        )

        result = await CodeValidator(tmp_path).validate_single_file(target)

        assert result["is_valid"] is True
        assert result["syntax_errors"] == []

    @pytest.mark.asyncio
    async def test_pytest_fixture_bound_locally_is_not_flagged(self, tmp_path):
        """测试里用 Mock() 自己构造的同名对象属于本地绑定，不应误报。"""
        from app.agent.code_validator import CodeValidator

        target = tmp_path / "test_hi.py"
        target.write_text(
            "from unittest.mock import Mock\n\n"
            "def test_output():\n"
            "    capsys = Mock()\n"
            "    capsys.readouterr.return_value.out = 'ok'\n",
            encoding="utf-8",
        )

        result = await CodeValidator(tmp_path).validate_single_file(target)

        assert result["is_valid"] is True
