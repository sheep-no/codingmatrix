import ast

import pytest

from app.agent import utils


@pytest.mark.parametrize(
    ("label", "file_path"),
    (
        ("app/main.py", "app/main.py"),
        ("File: src/app.ts", "src/app.ts"),
        ("`src/calc.py`", "src/calc.py"),
        ("# src/calc.py", "src/calc.py"),
        ("文件：src/calc.py", "src/calc.py"),
    ),
)
def test_strip_leading_file_label(label, file_path):
    content = f"{label}\nprint('ready')\n"

    assert utils.strip_leading_file_label(content, file_path) == "print('ready')\n"


def test_strip_leading_file_label_with_blank_line_after_label():
    content = "src/calc.py\n\n# merged\ndef add(a, b):\n    return a + b\n"

    assert utils.strip_leading_file_label(content, "src/calc.py") == (
        "# merged\ndef add(a, b):\n    return a + b\n"
    )


def test_strip_leading_file_label_does_not_strip_similar_path():
    content = "tests/src/calc.py\ndef add(a, b):\n    return a + b\n"

    assert utils.strip_leading_file_label(content, "src/calc.py") == content


def test_strip_leading_file_label_preserves_regular_first_line():
    content = "from pathlib import Path\n"

    assert utils.strip_leading_file_label(content, "app/main.py") == content


def test_describe_agent_prefers_role_name_over_object_repr():
    class FrontendEngineer:
        role_name = "前端工程师"

    assert utils.describe_agent(FrontendEngineer()) == "前端工程师"
    assert utils.describe_agent("后端工程师") == "后端工程师"
    assert utils.describe_agent(
        "<app.agent.backend_engineer.BackendEngineer object at 0x7f00>"
    ) == "BackendEngineer"


@pytest.mark.parametrize(
    "source",
    (
        "import hello\ndef f(hello):\n    return hello.missing()\n",
        "import hello\ndef f():\n    hello = object()\n    return hello.missing\n",
        "import hello\nfor hello in []:\n    hello.missing()\n",
        "import hello\nwith open('x') as hello:\n    hello.missing()\n",
        "import hello\nxs = [hello.missing for hello in []]\n",
        "import hello\nimport other as hello\nhello.main()\n",
        "import hello\ndef hello():\n    pass\nhello.main()\n",
    ),
)
def test_module_attribute_usages_ignore_shadowed_names(source):
    assert utils.python_module_attribute_usages(
        ast.parse(source), {"hello"}
    ) == []


def test_module_attribute_usages_keep_real_module_access():
    source = "import hello\nclass C:\n    def m(self):\n        return hello.main()\n"

    assert utils.python_module_attribute_usages(
        ast.parse(source), {"hello"}
    ) == [("hello", "main")]


def test_module_attribute_usages_respect_setattr_raising_false():
    skipped = (
        "import hello\ndef t(mp):\n"
        "    mp.setattr(hello, 'x', 1, raising=False)\n"
    )
    checked = "import hello\ndef t(mp):\n    mp.setattr(hello, 'x', 1)\n"

    assert utils.python_module_attribute_usages(ast.parse(skipped), {"hello"}) == []
    assert utils.python_module_attribute_usages(ast.parse(checked), {"hello"}) == [
        ("hello", "x")
    ]


def test_bound_names_covers_imports_arguments_and_stores():
    tree = ast.parse(
        "import os\n"
        "from x import y\n"
        "def f(arg):\n"
        "    local = 1\n"
        "    return arg, local\n"
    )

    assert utils.python_bound_names(tree) >= {"os", "y", "arg", "local", "f"}


@pytest.mark.parametrize(
    ("source", "expected"),
    (
        ("from src.hello import main\n\ndef t():\n    src.hello.main()\n", {"src"}),
        ("import src.hello\n\ndef t():\n    src.hello.main()\n", set()),
        ("import src\n\ndef t():\n    src.hello.main()\n", set()),
        ("from src.hello import main\n\ndef t():\n    main()\n", set()),
    ),
)
def test_undefined_module_bases(source, expected):
    assert utils.python_undefined_module_bases(
        ast.parse(source), {"src", "hello"}
    ) == expected


def test_clean_code_block_strips_leading_think_block():
    content = "<think>let me plan</think>\n```python\nx = 1\n```"

    assert utils.clean_code_block(content) == "x = 1"


def test_clean_code_block_keeps_think_literal_inside_code():
    content = 'PROMPT = "<think>请思考</think>"\ndef build():\n    return PROMPT\n'

    assert utils.clean_code_block(content) == content.strip()


def test_clean_code_block_keeps_thinking_literal_in_docstring():
    content = '"""解释 <thinking> 标签的用法"""\ndef doc():\n    pass\n'

    assert utils.clean_code_block(content) == content.strip()


def test_reusable_existing_file_content_accepts_complete_python():
    content = "def main():\n    print('Hello World')\n\nif __name__ == '__main__':\n    main()\n"
    reusable, reason = utils.reusable_existing_file_content("hello.py", content)
    assert reusable is True
    assert reason == ""


def test_reusable_existing_file_content_rejects_stub_and_metadata():
    stub_ok, stub_reason = utils.reusable_existing_file_content("app.py", "pass\n")
    assert stub_ok is False
    assert stub_reason

    meta_ok, meta_reason = utils.reusable_existing_file_content(
        "main.py",
        '{"status": "ok", "message": "file written", "file_path": "main.py"}',
    )
    assert meta_ok is False
    assert meta_reason


def test_extract_rejects_tool_call_json_before_persistence(tmp_path):
    content = '{"tool":"read_file","params":{"path":"app/models.py"}}'
    assert utils.is_placeholder_content(content, "app/models.py")[0] is True


def test_placeholder_accepts_tool_registry_data():
    """工具注册表里的 {"tool": ..., "params": ...} 是合法业务数据，不是泄漏。"""
    content = (
        "TOOLS = [\n"
        '    {"tool": "search", "params": {"q": "text"}},\n'
        '    {"tool": "calc", "params": {"expr": "1+1"}},\n'
        "]\n"
        "\n"
        "\n"
        "def get_tool(name):\n"
        '    return next((t for t in TOOLS if t["tool"] == name), None)\n'
    )

    assert utils.is_placeholder_content(content, "app/tools.py")[0] is False


def test_placeholder_accepts_llm_function_schema():
    content = (
        'SCHEMA = {"tool": "get_weather", "params": {"city": "beijing"}}\n'
        "\n"
        "\n"
        "def build_prompt(schema):\n"
        "    return str(schema)\n"
    )

    assert utils.is_placeholder_content(content, "app/llm.py")[0] is False


def test_placeholder_rejects_whole_content_tool_call_json():
    assert utils.is_placeholder_content('{"tool": "search"}\n', "app/x.py")[0] is True


def test_placeholder_accepts_module_docstring_with_reexports():
    content = '"""Module: app.services"""\nfrom .auth import login\n'

    assert utils.is_placeholder_content(content, "app/__init__.py")[0] is False


def test_placeholder_accepts_small_implementation_with_todo_comment():
    content = "# TODO: 支持环境变量\ndef get():\n    return 1\n"

    assert utils.is_placeholder_content(content, "app/config.py")[0] is False


def test_placeholder_rejects_todo_without_effective_code():
    assert utils.is_placeholder_content("# TODO: implement\n", "app/mod.py")[0] is True


def test_placeholder_rejects_truncated_llm_output():
    content = '''import json
from fastapi import FastAPI

app = FastAPI()

@router.post("/login")
async def login():
    return {"access_token": "token123"}

# 其他路由和功能保持不变
# ...（后续代码与用户提供的原始代码相同，未展示完整）
'''
    is_placeholder, reason = utils.is_placeholder_content(content, "main.py")
    assert is_placeholder is True
    assert reason


def test_placeholder_accepts_comment_about_unchanged_code():
    """注释里说明「其余代码保持不变」是完整代码的一部分，不是截断声明。"""
    content = "# 其余代码保持不变\ndef run():\n    return 1\n"

    assert utils.is_placeholder_content(content, "app/svc.py")[0] is False


def test_placeholder_accepts_english_comment_about_unchanged_code():
    content = "# rest of the code remains the same\ndef run():\n    return 1\n"

    assert utils.is_placeholder_content(content, "app/svc.py")[0] is False


def test_placeholder_still_rejects_truncation_tail():
    content = "def a():\n    return 1\n\n# 其余代码保持不变\n"

    assert utils.is_placeholder_content(content, "app/svc.py")[0] is True


def test_placeholder_accepts_pass_only_package_entry():
    """仅含 pass 的 __init__.py 是合法的空包声明。"""
    for content in ("pass\n", '"""App package."""\n\npass\n'):
        assert utils.is_placeholder_content(content, "app/__init__.py")[0] is False


def test_placeholder_still_rejects_pass_only_regular_module():
    assert utils.is_placeholder_content("pass\n", "app/service.py")[0] is True


def test_placeholder_accepts_docs_with_changelog_prose():
    content = "# 更新日志\n\n## v1.2\n\n- 新增登录接口\n- 其他代码保持不变\n"

    assert utils.is_placeholder_content(content, "README.md")[0] is False


def test_placeholder_accepts_docs_with_english_truncation_prose():
    content = "# Guide\n\nAfter the change, the rest of the code remains the same.\n"

    assert utils.is_placeholder_content(content, "docs/guide.md")[0] is False


def test_compact_project_context_keeps_current_file_only():
    context = {
        "requirement": "工单服务",
        "architecture": {
            "language": "python",
            "tech_stack": ["fastapi"],
            "file_plan": [
                {"path": "main.py", "file_type": "entry", "description": "入口", "imports": [], "contract": {"exports": ["app"]}},
                {"path": "models.py", "file_type": "model", "description": "模型"},
            ],
        },
    }
    compact = utils.compact_project_context_for_file("main.py", context)
    assert "models.py" not in compact
    assert "工单服务" in compact
    assert "entry" in compact


def test_compact_project_context_keeps_original_content_for_modify():
    context = {
        "requirement": "补全 subtract 和 multiply",
        "original_content": "from calc import add, subtract, multiply\nprint(add(1, 2)\n",
        "modification_reason": "补上 main.py 缺失的右括号",
        "architecture": {
            "language": "python",
            "file_plan": [
                {"path": "main.py", "file_type": "entry", "description": "入口"},
            ],
        },
    }
    compact = utils.compact_project_context_for_file("main.py", context)
    assert "from calc import add, subtract, multiply" in compact
    assert "is_modification" in compact
    assert "补上 main.py 缺失的右括号" in compact


@pytest.mark.asyncio
async def test_validate_language_with_llm_skips_model_call_for_python():
    called = []

    async def llm_caller(_prompt):
        called.append(1)
        return "NO"

    is_valid, reason = await utils.validate_language_with_llm(
        file_path="main.py",
        content="def main():\n    return 'ready'\n",
        expected_language="Python",
        llm_caller=llm_caller,
    )

    assert is_valid is True
    assert reason == ""
    assert called == []
