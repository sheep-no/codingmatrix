"""
Task Decomposer - 任务分解器

使用 LLM 将自然语言请求分解为任务图 JSON
"""

import json
import logging
import uuid
from pathlib import Path
from typing import Any, List

from app.agent.models import DEFAULT_REASONING_MODEL
from app.schema.workflow import (
    FileOperation,
    TaskGraph,
    TaskNode,
    TaskType,
    normalize_file_operation,
)
from app.utils import call_llm

logger = logging.getLogger(__name__)

DEFAULT_MODEL = DEFAULT_REASONING_MODEL

_VALID_ON_FAILURE = ("fail", "skip", "fallback")

# 提示词文件路径
_SKILL_DIR = Path(__file__).parent.parent.parent.parent / "skills" / "workflow-planner"
_PROMPT_FILE = _SKILL_DIR / "system_prompt.md"


def _normalize_on_failure(value: Any, node_id: Any = None) -> str:
    """把 LLM 给出的失败策略归一化到受支持取值，未知值回落 fail。"""
    if value in _VALID_ON_FAILURE:
        return value
    if value is not None:
        logger.warning(f"节点 {node_id} 的 on_failure 取值非法: {value!r}，回落 fail")
    return "fail"


def _load_system_prompt() -> str:
    """从 skills 目录加载系统提示词"""
    try:
        if _PROMPT_FILE.exists():
            return _PROMPT_FILE.read_text(encoding="utf-8").strip()
    except Exception as e:
        logger.warning(f"加载提示词文件失败: {e}，使用内置默认")
    else:
        logger.warning(f"提示词文件不存在: {_PROMPT_FILE}，使用内置默认")

    # 内置默认提示词（兜底）
    return """你是一个任务规划专家。你的任务是将用户的自然语言请求分解为结构化的任务图。

任务图格式：
{
  "nodes": [
    {
      "id": "node_1",
      "type": "web_search|code_execution|chart_generation|file_processing|llm_call|conditional|human_approval|http_request|data_transform",
      "params": {...},
      "depends_on": [],
      "retry": {"max_retries": 2, "retry_delay": 1.0, "backoff_factor": 2.0},
      "on_failure": "fail|skip"
    }
  ]
}

支持的节点类型：
1. web_search - 执行网络搜索
   params: query, count, lang, with_summary
2. code_execution - 执行代码
   params: code, language, timeout, output_variable
   - code 必须是可直接运行的完整脚本，禁止使用顶层 return；需要输出结果时用 print，建议 print(json.dumps(result, ensure_ascii=False))
   - 下游节点需要读取结果时，填写 output_variable；结果取脚本 stdout 的 JSON
   - 简单任务优先用一个代码节点完成，避免拆成多个节点后依赖未声明的变量
3. chart_generation - 生成图表
   params: chart_type, title, data, x_label, y_label
4. file_processing - 处理文件
   params: operation, path, content, source, destination
   operation 仅允许：read, write, copy, move, delete, create_dir, list_dir
5. llm_call - 调用大语言模型处理文本
   params: prompt, model, system_prompt, temperature, max_tokens, input_variable, output_variable
6. conditional - 条件分支判断
   params: variable, operator(==,!=,>,>=,<,<=,in,contains,is_empty), value, true_branch, false_branch
7. human_approval - 人工审批确认
   params: prompt, options, default_option, timeout, input_variable
8. http_request - 调用外部 API
   params: url, method, headers, body, params, timeout
9. data_transform - 数据转换处理
   params: operation(map,filter,pick,merge,template,sort,slice,flatten,unique), input_variable, output_variable, config

注意：
- 每个节点必须有唯一 ID (如 node_1, node_2)
- depends_on 表示依赖关系，空数组表示无依赖
- 必须遵循依赖顺序：A 依赖 B 时，A 的 depends_on 应包含 B
- params 根据节点类型包含相应参数
- retry 可选，配置重试策略（max_retries: 0-5, retry_delay: 秒, backoff_factor: 退避因子）
- on_failure 可选，失败策略：fail（默认，中断）, skip（跳过继续）

请直接返回 JSON，不要包含任何解释。"""


class TaskDecomposerError(Exception):
    """任务分解器异常"""
    pass


class TaskDecomposer:
    """
    任务分解器

    使用 LLM 将自然语言请求分解为结构化任务图
    """

    USER_PROMPT_TEMPLATE = """将以下自然语言请求分解为任务图：

"{request}"

请直接返回 JSON 格式的任务图。"""

    def __init__(self, model: str = DEFAULT_MODEL):
        """
        初始化任务分解器

        Args:
            model: 使用的模型
        """
        self.model = model
        # 提示词文件读取推迟到实例化时，避免模块导入副作用
        self.system_prompt = _load_system_prompt()

    async def decompose(self, request: str) -> TaskGraph:
        """
        将自然语言请求分解为任务图

        Args:
            request: 自然语言请求

        Returns:
            TaskGraph: 任务图

        Raises:
            TaskDecomposerError: 分解失败
        """
        try:
            prompt = self._build_prompt(request)
            response = await call_llm(
                model=self.model,
                prompt=prompt,
                stream=False,
                temperature=0.3,
            )

            task_graph = self._parse_response(response, request)
            return task_graph

        except json.JSONDecodeError as e:
            logger.error(f"JSON 解析失败: {e}")
            raise TaskDecomposerError(f"无法解析 LLM 响应为 JSON: {e}")
        except Exception as e:
            logger.error(f"任务分解失败: {e}")
            raise TaskDecomposerError(f"任务分解失败: {e}")

    def _build_prompt(self, request: str) -> str:
        """
        构建提示词

        Args:
            request: 自然语言请求

        Returns:
            完整提示词
        """
        operations = ", ".join(operation.value for operation in FileOperation)
        runtime_guide = (
            "运行时参数约束（必须遵守）：\n"
            f"- file_processing.operation 仅允许：{operations}。"
            "创建或覆盖文件用 write，创建目录用 create_dir，列出目录用 list_dir；"
            "不要使用 create/mkdir/ls 等别名。\n"
            "- code_execution 在独立 Python 进程运行，json/os/sys/re/math/datetime/"
            "pathlib/collections/itertools/statistics/csv/time/random 已预置，"
            "可直接 import 或使用。\n"
        )
        return (
            f"{self.system_prompt}\n\n{runtime_guide}\n"
            f"{self.USER_PROMPT_TEMPLATE.format(request=request)}"
        )

    def _parse_response(self, response: Any, original_request: str) -> TaskGraph:
        """
        解析 LLM 响应

        Args:
            response: LLM 响应
            original_request: 原始请求

        Returns:
            TaskGraph
        """
        if isinstance(response, dict):
            choices = response.get('choices')
            if choices and len(choices) > 0:
                message = choices[0].get('message', {})
                content = message.get('content', '') or ''
            else:
                content = json.dumps(response, ensure_ascii=False)
        elif hasattr(response, 'choices'):
            content = response.choices[0].message.content
        else:
            content = str(response)

        content = content or ''
        content = content.strip()

        if content.startswith("```json"):
            content = content[7:]
        elif content.startswith("```"):
            content = content[3:]
        if content.endswith("```"):
            content = content[:-3]

        content = content.strip()

        try:
            data = json.loads(content)
        except json.JSONDecodeError as e:
            # 兼容模型在 JSON 前后附带说明文字的情况，尝试提取首个完整对象
            start = content.find("{")
            end = content.rfind("}")
            if start != -1 and end > start:
                try:
                    data = json.loads(content[start:end + 1])
                except json.JSONDecodeError:
                    data = None
            else:
                data = None

            if data is None:
                logger.error(f"JSON 解析失败，原始内容: {content[:500]}")
                raise TaskDecomposerError(f"无法解析 LLM 响应为 JSON: {e}")

        nodes = []
        for node_data in data.get("nodes", []):
            node_type_str = node_data.get("type", "")
            try:
                node_type = TaskType(node_type_str)
            except ValueError:
                logger.warning(f"未知节点类型: {node_type_str}，跳过")
                continue

            params = node_data.get("params", {}) or {}
            if node_type == TaskType.FILE_PROCESSING and isinstance(params, dict):
                params = dict(params)
                if "operation" in params:
                    params["operation"] = normalize_file_operation(
                        params["operation"]
                    )

            node = TaskNode(
                id=node_data.get("id", f"node_{len(nodes) + 1}"),
                type=node_type,
                params=params,
                depends_on=node_data.get("depends_on", []),
                retry=node_data.get("retry"),
                on_failure=_normalize_on_failure(
                    node_data.get("on_failure"), node_data.get("id")
                ),
            )
            nodes.append(node)

        self._infer_code_output_variables(nodes)

        node_ids = [node.id for node in nodes]
        duplicates = sorted({nid for nid in node_ids if node_ids.count(nid) > 1})
        if duplicates:
            raise TaskDecomposerError(f"任务图存在重复节点 ID: {duplicates}")

        known_ids = set(node_ids)
        for node in nodes:
            missing = [dep for dep in node.depends_on if dep not in known_ids]
            if missing:
                raise TaskDecomposerError(
                    f"节点 {node.id} 依赖不存在的节点: {missing}"
                )

        workflow_id = f"wf_{uuid.uuid4().hex[:8]}"

        return TaskGraph(
            workflow_id=workflow_id,
            nodes=nodes,
        )

    @staticmethod
    def _infer_code_output_variables(nodes: List[TaskNode]) -> None:
        """代码节点未声明输出变量时，从唯一的下游输入变量反推。"""
        for node in nodes:
            if node.type != TaskType.CODE_EXECUTION:
                continue
            params = node.params or {}
            if params.get("output_variable"):
                continue
            consumer_variables = {
                child.params.get("input_variable")
                for child in nodes
                if node.id in child.depends_on
                and isinstance(child.params.get("input_variable"), str)
                and child.params.get("input_variable")
            }
            if len(consumer_variables) == 1:
                params["output_variable"] = consumer_variables.pop()
                node.params = params

    def validate_result(self, task_graph: TaskGraph) -> List[str]:
        """
        验证分解结果

        Args:
            task_graph: 任务图

        Returns:
            错误列表，空列表表示有效
        """
        errors = []

        if not task_graph.nodes:
            errors.append("任务图中没有节点")

        node_ids = [node.id for node in task_graph.nodes]
        if len(node_ids) != len(set(node_ids)):
            errors.append("存在重复的节点 ID")

        for node in task_graph.nodes:
            if not isinstance(node.type, TaskType):
                errors.append(f"节点 {node.id} 有无效类型: {node.type}")

            for dep_id in node.depends_on:
                if dep_id not in node_ids:
                    errors.append(f"节点 {node.id} 依赖不存在的节点: {dep_id}")

        return errors


async def decompose_request(
    request: str,
    model: str = DEFAULT_MODEL
) -> TaskGraph:
    """
    便捷函数：分解自然语言请求

    Args:
        request: 自然语言请求
        model: 使用的模型

    Returns:
        TaskGraph
    """
    decomposer = TaskDecomposer(model=model)
    return await decomposer.decompose(request)
