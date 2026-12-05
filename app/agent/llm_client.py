"""
统一 LLM 调用层

封装 call_llm，添加并发控制、超时保护、成本追踪、性能记录。
替代各文件中重复实现的 LLM 调用逻辑。

用法：
    from app.agent.llm_client import LLMClient

    client = LLMClient(model_name="Qwen/Qwen3.5-4B", cost_tracker=tracker)
    result = await client.call("你好", system_prompt="你是一个助手")
"""

import asyncio
import json
import logging
import time
from collections.abc import Awaitable, Callable
from typing import Any

import httpx

from app.agent.dynamic_model_router import LayeredModelRouter, get_dynamic_router
from app.core.llm_errors import (
    error_code_of,
    fatal_error_message,
    is_fatal_llm_error,
)
from app.utils import call_llm

logger = logging.getLogger(__name__)

# 流式 chunk 回调签名: (content_delta, reasoning_delta) -> None
StreamChunkCallback = Callable[[str, str], Awaitable[None]]

MAX_CONCURRENT_LLM_CALLS = 6
MAX_CONCURRENT_PER_MODEL = 2  # 同一模型最多 2 个并发请求，避免 503 过载
# 按模型信号量缓存的条目上限。超出后回收空闲条目，避免动态模型名令模块级
# dict 无界增长（LC8）。
MAX_CACHED_MODEL_SEMAPHORES = 64
_global_semaphore: asyncio.Semaphore | None = None
_model_semaphores: dict[str, asyncio.Semaphore] = {}
_model_semaphore_limits: dict[str, int] = {}

# 智谱免费档按模型限流；未列出的模型沿用 MAX_CONCURRENT_PER_MODEL。
MODEL_CONCURRENCY_LIMITS = {
    "glm-4.7-flash": 1,
    "glm-4-flash-250414": 20,
    "glm-z1-flash": 6,
}


def get_global_semaphore() -> asyncio.Semaphore:
    global _global_semaphore
    if _global_semaphore is None:
        _global_semaphore = asyncio.Semaphore(MAX_CONCURRENT_LLM_CALLS)
    return _global_semaphore


def _normalized_model_key(model_name: str) -> str:
    """把模型名归一化为并发限制表的键（小写、去空白、去 provider 前缀）。"""
    key = (model_name or "").strip().lower()
    for name in MODEL_CONCURRENCY_LIMITS:
        if key == name or key.endswith("/" + name):
            return name
    return key


def concurrency_limit_for(model_name: str) -> int:
    """返回指定模型的并发上限。"""
    key = _normalized_model_key(model_name)
    if key in MODEL_CONCURRENCY_LIMITS:
        return MODEL_CONCURRENCY_LIMITS[key]
    return MAX_CONCURRENT_PER_MODEL


def get_model_semaphore(model_name: str) -> asyncio.Semaphore:
    """获取按模型的并发信号量。

    缓存键须与并发上限同源归一化，否则同一模型的大小写或带 provider 前缀写法
    会各自建一个信号量，免费档的并发上限形同虚设。
    """
    key = _normalized_model_key(model_name)
    limit = concurrency_limit_for(model_name)
    existing = _model_semaphores.get(key)
    if existing is None or _model_semaphore_limits.get(key) != limit:
        existing = asyncio.Semaphore(limit)
        _model_semaphores[key] = existing
        _model_semaphore_limits[key] = limit
        _evict_idle_model_semaphores(keep=key)
    return existing


def _evict_idle_model_semaphores(keep: str) -> None:
    """缓存超过上限时回收空闲信号量（LC8）。

    只回收当前无持有者的条目（`_value` 等于其上限）。回收仍在使用/排队的信号量
    会让同一模型拿到两个不同信号量，并发上限失效，因此必须保留。
    """
    if len(_model_semaphores) <= MAX_CACHED_MODEL_SEMAPHORES:
        return
    for key in list(_model_semaphores):
        if len(_model_semaphores) <= MAX_CACHED_MODEL_SEMAPHORES:
            break
        if key == keep:
            continue
        limit = _model_semaphore_limits.get(key, MAX_CONCURRENT_PER_MODEL)
        if _model_semaphores[key]._value >= limit:
            _model_semaphores.pop(key, None)
            _model_semaphore_limits.pop(key, None)


class LLMClientError(Exception):
    """LLM 调用不可恢复错误"""

    def __init__(self, message: str, code: str | None = None):
        super().__init__(message)
        self.code = code
        self.message = message


class LLMClient:
    """统一 LLM 客户端

    Args:
        model_name: 模型名称
        task_type: 任务类型（generate/review/test）
        api_key_token: API Key
        provider_id: 提供商 ID
        cost_tracker: 成本追踪器（可选）
        complexity: 复杂度级别（影响超时和重试）
        semaphore: 自定义并发信号量（默认使用全局）
    """

    def __init__(
        self,
        model_name: str,
        task_type: str = "generate",
        api_key_token: str | None = None,
        provider_id: str | None = None,
        cost_tracker=None,
        complexity: str = "medium",
        semaphore: asyncio.Semaphore | None = None,
        cancel_event: asyncio.Event | None = None,
    ):
        self.model_name = model_name
        self.task_type = task_type
        self.api_key_token = api_key_token
        self.provider_id = provider_id
        self._cost_tracker = cost_tracker
        self._complexity = complexity
        self._semaphore = semaphore if semaphore is not None else get_global_semaphore()
        self._model_semaphore = get_model_semaphore(model_name)  # 按模型并发限制
        self._cancel_event = cancel_event
        self._model_config = LayeredModelRouter.get_model_config(
            model_name, task_type=task_type, api_key_token=api_key_token
        )
        self._disable_fallback = self._check_disable_fallback()

    def _check_disable_fallback(self) -> bool:
        """检查用户降级链偏好是否为 disabled"""
        if not self.api_key_token:
            return False
        try:
            from app.services.apikey_manager import get_apikey_manager
            manager = get_apikey_manager()
            pref = manager.get_fallback_preference_by_token(self.api_key_token)
            if pref and pref.get("fallback_preference") == "disabled":
                return True
        except Exception as e:
            logger.debug(f"检查降级链偏好失败（非致命）: {e}")
        return False

    async def call(self, prompt: str, system_prompt: str = "", stream: bool = False, thinking_budget: int | None = None) -> str:
        """调用 LLM

        Args:
            prompt: 用户 prompt
            system_prompt: 系统 prompt
            thinking_budget: 覆盖模型默认的 thinking budget（None=使用默认，0=禁用思考）

        Returns:
            LLM 输出文本

        Raises:
            ValueError: 传入 stream=True（流式必须用 call_stream）
            LLMClientError: 不可恢复错误（401/403）
        """
        if stream:
            raise ValueError("call() 不支持流式，请改用 call_stream()")
        return await self._call_internal(prompt, system_prompt, thinking_budget=thinking_budget)

    async def call_stream(
        self,
        prompt: str,
        system_prompt: str = "",
        on_chunk: StreamChunkCallback | None = None,
        thinking_budget: int | None = None,
    ) -> str:
        """流式调用 LLM，逐 token 回调

        当 LLM 返回 SSE 流时，每个 chunk 都会调用 on_chunk(content_delta, reasoning_delta)。
        reasoning_delta 是 DeepSeek-R1 等推理模型的思考内容（reasoning_content 字段），
        content_delta 是正常回复内容（content 字段）。

        Args:
            prompt: 用户 prompt
            system_prompt: 系统 prompt
            on_chunk: 异步回调函数 (content_delta: str, reasoning_delta: str) -> None
            thinking_budget: 覆盖模型默认的 thinking budget（None=使用默认，0=禁用思考）

        Returns:
            LLM 完整输出文本（content 字段，不含 reasoning）
        """
        if on_chunk is None:
            raise ValueError("call_stream 必须传入 on_chunk 回调")

        start_time = time.time()
        await (await get_dynamic_router()).start_call(self.model_name)

        try:
            # 流式消费全程必须持有模型额度：迭代器一旦返回，上游连接仍在持续
            # 输出 token，若此时释放额度，并发=1 的免费档会被并发流打穿。
            if self._semaphore:
                if self._cancel_event and self._cancel_event.is_set():
                    raise asyncio.CancelledError("请求已取消")
                # 先按模型后全局：等待模型额度时不占用全局槽，否则某模型队列的
                # 等待者会占满全局额度，令其它模型即使额度空闲也全部饿死（LC2）。
                # 嵌套上下文保证在等待内层额度时被取消也会释放外层额度（LC5）。
                async with self._model_semaphore, self._semaphore:
                    full_content, _full_reasoning, response = await self._consume_stream(
                            prompt, system_prompt, on_chunk, thinking_budget=thinking_budget
                        )
            else:
                full_content, _full_reasoning, response = await self._consume_stream(
                    prompt, system_prompt, on_chunk, thinking_budget=thinking_budget
                )
            latency_ms = (time.time() - start_time) * 1000
            await (await get_dynamic_router()).record_call(
                self.model_name, success=True, latency_ms=latency_ms
            )

            self._record_usage(response, start_time)
            return full_content

        except asyncio.CancelledError:
            latency_ms = (time.time() - start_time) * 1000
            await (await get_dynamic_router()).record_call(
                self.model_name, success=False, latency_ms=latency_ms, error="cancelled"
            )
            raise

        except asyncio.TimeoutError:
            latency_ms = (time.time() - start_time) * 1000
            await (await get_dynamic_router()).record_call(
                self.model_name, success=False, latency_ms=latency_ms, error="timeout"
            )
            logger.error(f"LLM 流式调用超时 ({self._model_config.get('timeout', 300)}s): {self.model_name}")
            raise LLMClientError(
                f"LLM 流式调用超时 ({self._model_config.get('timeout', 300)}s): {self.model_name}"
            ) from None

        except Exception as e:
            latency_ms = (time.time() - start_time) * 1000
            error_msg = str(e) or f"{type(e).__name__}(无消息)"
            await (await get_dynamic_router()).record_call(
                self.model_name, success=False, latency_ms=latency_ms, error=error_msg
            )
            logger.error(f"LLM 流式调用失败: {self.model_name} - [{type(e).__name__}] {e}")

            if is_fatal_llm_error(e):
                raise LLMClientError(
                    fatal_error_message(e), code=error_code_of(e)
                ) from e

            if isinstance(e, httpx.HTTPStatusError) and e.response.status_code in (401, 403):
                raise LLMClientError(
                    f"认证失败 (HTTP {e.response.status_code})，请检查 API Key 配置",
                    code="LLM_AUTH_FAILED",
                ) from e

            raise LLMClientError(f"LLM 流式调用失败: {self.model_name} - {e}") from e

    async def _consume_stream(
        self,
        prompt: str,
        system_prompt: str,
        on_chunk: StreamChunkCallback,
        thinking_budget: int | None = None,
    ) -> tuple[str, str, dict[str, Any]]:
        """消费 LLM 流式响应，返回 (full_content, full_reasoning, last_response_meta)

        适配器在 stream=True 时返回 AsyncIterator[str]，每行是 OpenAI 兼容格式的 JSON chunk 字符串。
        """
        effective_thinking_budget = thinking_budget if thinking_budget is not None else self._model_config.get("thinking_budget", 0)

        async def _do_call_stream():
            return await call_llm(
                model=self.model_name,
                prompt=prompt,
                system_prompt=system_prompt,
                stream=True,
                max_tokens=self._model_config["max_tokens"],
                thinking_budget=effective_thinking_budget,
                temperature=self._model_config["temperature"],
                api_key_token=self.api_key_token,
                provider_id=self.provider_id,
                disable_fallback=self._disable_fallback,
                cancel_event=self._cancel_event,
                _skip_semaphore=True,
                # 本类随后自行 record_call，跳过 call_llm 内部记账避免双计。
                _skip_health_recording=True,
            )

        call_timeout = self._model_config.get("timeout", 300)

        # 并发额度由 call_stream 在整个消费期间持有，这里不再重复获取。
        stream_iter = await asyncio.wait_for(_do_call_stream(), timeout=call_timeout)

        # stream_iter 可能是 AsyncIterator[str] 或 coroutine
        if asyncio.iscoroutine(stream_iter):
            stream_iter = await stream_iter

        # 流中途挂起（连接半开/上游无响应）不能无限等待：对每次取下一个 chunk
        # 施加空闲超时。用逐块超时而非整体超时，避免正常的长文本生成被截断（LC3）。
        iterator = stream_iter.__aiter__()

        full_content = ""
        full_reasoning = ""
        last_meta: dict[str, Any] = {}
        consume_started = time.monotonic()
        first_content_logged = False
        first_reasoning_logged = False
        chunk_n = 0

        while True:
            try:
                chunk_str = await asyncio.wait_for(
                    iterator.__anext__(), timeout=call_timeout
                )
            except StopAsyncIteration:
                break
            chunk_n += 1
            if not chunk_str:
                continue
            chunk_str = chunk_str.strip()
            if not chunk_str or chunk_str == "[DONE]":
                continue
            chunk_str = chunk_str.removeprefix("data: ")

            try:
                chunk = json.loads(chunk_str)
            except json.JSONDecodeError:
                logger.debug(f"流式 chunk 无法解析: {chunk_str[:100]}")
                continue

            choices = chunk.get("choices") or []
            if not choices:
                # 可能是 usage-only 末尾 chunk
                if chunk.get("usage"):
                    last_meta = chunk
                continue

            delta = choices[0].get("delta", {}) or {}
            content_delta = delta.get("content", "") or ""
            reasoning_delta = delta.get("reasoning_content", "") or ""

            if content_delta:
                full_content += content_delta
                if not first_content_logged:
                    first_content_logged = True
                    logger.info(
                        "[SF-STREAM] first_content model=%s t=%.3fs chunk=%d chars=%d",
                        self.model_name,
                        time.monotonic() - consume_started,
                        chunk_n,
                        len(content_delta),
                    )
            if reasoning_delta:
                full_reasoning += reasoning_delta
                if not first_reasoning_logged:
                    first_reasoning_logged = True
                    logger.info(
                        "[SF-STREAM] first_reasoning model=%s t=%.3fs chunk=%d chars=%d",
                        self.model_name,
                        time.monotonic() - consume_started,
                        chunk_n,
                        len(reasoning_delta),
                    )

            if content_delta or reasoning_delta:
                try:
                    await on_chunk(content_delta, reasoning_delta)
                except Exception as e:
                    logger.debug(f"on_chunk 回调失败（非致命）: {e}")

            # 捕获 usage（最后一个 chunk 通常带 usage）
            if chunk.get("usage"):
                last_meta = chunk

        logger.info(
            "[SF-STREAM] consume_end model=%s t=%.3fs chunks=%d content_chars=%d reasoning_chars=%d",
            self.model_name,
            time.monotonic() - consume_started,
            chunk_n,
            len(full_content),
            len(full_reasoning),
        )
        # 合成兼容的 response dict 以复用 cost tracking
        synthetic_response: dict[str, Any] = {
            "choices": [{"message": {"content": full_content}}],
            "usage": last_meta.get("usage", {}),
        }
        return full_content, full_reasoning, synthetic_response

    def _record_usage(self, response: dict[str, Any], start_time: float) -> None:
        """记录成本追踪"""
        usage = response.get("usage", {}) if response else {}
        if usage and self._cost_tracker:
            prompt_tokens = usage.get("prompt_tokens", 0)
            completion_tokens = usage.get("completion_tokens", 0)
            cost_per_1m_input = self._model_config.get("cost_per_1m_input", 0.0)
            cost_per_1m_output = self._model_config.get("cost_per_1m_output", 0.0)
            cost_usd = (
                prompt_tokens * cost_per_1m_input + completion_tokens * cost_per_1m_output
            ) / 1_000_000
            self._cost_tracker.add_usage(
                self.model_name, prompt_tokens, completion_tokens, cost_usd
            )

    async def _call_internal(
        self,
        prompt: str,
        system_prompt: str = "",
        on_chunk: StreamChunkCallback | None = None,
        thinking_budget: int | None = None,
    ) -> str:
        """非流式调用 LLM（call() 走此路径）

        流式必须用 call_stream；call() 对 stream=True 直接抛错，不再静默忽略。
        """
        start_time = time.time()
        await (await get_dynamic_router()).start_call(self.model_name)

        effective_thinking_budget = thinking_budget if thinking_budget is not None else self._model_config.get("thinking_budget", 0)

        try:
            async def _do_call():
                return await call_llm(
                    model=self.model_name,
                    prompt=prompt,
                    system_prompt=system_prompt,
                    stream=False,
                    max_tokens=self._model_config["max_tokens"],
                    thinking_budget=effective_thinking_budget,
                    temperature=self._model_config["temperature"],
                    api_key_token=self.api_key_token,
                    provider_id=self.provider_id,
                    disable_fallback=self._disable_fallback,
                    cancel_event=self._cancel_event,
                    _skip_semaphore=True,
                    # 本类随后自行 record_call，跳过 call_llm 内部记账避免双计。
                    _skip_health_recording=True,
                )

            call_timeout = self._model_config.get("timeout", 300)

            if self._semaphore:
                if self._cancel_event and self._cancel_event.is_set():
                    raise asyncio.CancelledError("请求已取消")
                # 先按模型后全局：等待模型额度时不占用全局槽，否则某模型队列的
                # 等待者会占满全局额度，令其它模型即使额度空闲也全部饿死（LC2）。
                # 嵌套上下文保证在等待内层额度时被取消也会释放外层额度（LC5）。
                async with self._model_semaphore, self._semaphore:
                    response = await asyncio.wait_for(_do_call(), timeout=call_timeout)
            else:
                response = await asyncio.wait_for(_do_call(), timeout=call_timeout)

            choices = response.get("choices", [])
            message = choices[0].get("message") if choices else None
            content = (message or {}).get("content", "") if choices else ""
            latency_ms = (time.time() - start_time) * 1000
            await (await get_dynamic_router()).record_call(
                self.model_name, success=True, latency_ms=latency_ms
            )

            self._record_usage(response, start_time)
            return content

        except asyncio.CancelledError:
            latency_ms = (time.time() - start_time) * 1000
            await (await get_dynamic_router()).record_call(
                self.model_name, success=False, latency_ms=latency_ms, error="cancelled"
            )
            raise

        except asyncio.TimeoutError:
            latency_ms = (time.time() - start_time) * 1000
            await (await get_dynamic_router()).record_call(
                self.model_name, success=False, latency_ms=latency_ms, error="timeout"
            )
            logger.error(f"LLM 调用超时 ({call_timeout}s): {self.model_name}")
            raise LLMClientError(f"LLM 调用超时 ({call_timeout}s): {self.model_name}") from None

        except Exception as e:
            latency_ms = (time.time() - start_time) * 1000
            error_msg = str(e) or f"{type(e).__name__}(无消息)"
            await (await get_dynamic_router()).record_call(
                self.model_name, success=False, latency_ms=latency_ms, error=error_msg
            )
            logger.error(f"LLM 调用失败: {self.model_name} - [{type(e).__name__}] {e}")

            if is_fatal_llm_error(e):
                raise LLMClientError(
                    fatal_error_message(e), code=error_code_of(e)
                ) from e

            if isinstance(e, httpx.HTTPStatusError) and e.response.status_code in (401, 403):
                raise LLMClientError(
                    f"认证失败 (HTTP {e.response.status_code})，请检查 API Key 配置",
                    code="LLM_AUTH_FAILED",
                ) from e

            raise LLMClientError(f"LLM 调用失败: {self.model_name} - {e}") from e

    @property
    def model_config(self) -> dict:
        return self._model_config

    @property
    def max_tokens(self) -> int:
        return self._model_config.get("max_tokens", 4096)

    @property
    def thinking_budget(self) -> int:
        return self._model_config.get("thinking_budget", 0)
