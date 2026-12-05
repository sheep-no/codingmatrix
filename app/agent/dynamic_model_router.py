"""动态模型路由器 - 基于延迟、成功率、队列深度的智能路由（支持全局健康感知）"""

import asyncio
import json
import logging
import os
import random
import sqlite3
import sys
import threading
import time
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, ClassVar

from app.agent.models import (
    DEFAULT_ARCHITECT_MODEL,
    DEFAULT_CODE_MODEL,
    DEFAULT_FAST_MODEL,
    DEFAULT_REASONING_MODEL,
)
from app.utils.aicloud.provider_router import ModelProvider
from app.utils.model_config_io import load_model_config, save_model_config
from app.utils.system_load import system_load_monitor

logger = logging.getLogger(__name__)

# Agent 运行时配置文件路径；该文件由 ModelConfigManager 从管理面配置派生生成。
AGENT_MODEL_CONFIG_PATH = os.path.join(os.path.dirname(__file__), "../../data/agent_model_config.yaml")

# 备选模型 ID → Key 映射（配置文件不可用时的兜底）
_FALLBACK_MODEL_ID_TO_KEY: dict[str, str] = {
    "deepseek-r1": DEFAULT_REASONING_MODEL,
    "qwen2.5-7b": "Qwen/Qwen2.5-7B-Instruct",
    "qwen3.5-4b": DEFAULT_CODE_MODEL,
    "qwen3-8b": DEFAULT_FAST_MODEL,
    "glm-z1-9b": DEFAULT_ARCHITECT_MODEL,
    "glm-4-9b": "THUDM/GLM-4-9B-0414",
}


_provider_map_cache: dict[str, Any] | None = None
_model_id_key_cache: dict[str, str] | None = None


def _dedupe_preserve_order(models: list[str]) -> list[str]:
    """按首次出现顺序去重模型列表（降级链重复项会让实际降级深度小于声明）"""
    seen: set = set()
    deduped: list[str] = []
    for model in models:
        if model and model not in seen:
            seen.add(model)
            deduped.append(model)
    return deduped


def _build_provider_map() -> dict[str, "ModelProvider"]:
    """从 Agent 运行时配置构建 model_name -> provider 映射。"""
    global _provider_map_cache
    try:
        config = load_model_config(Path(AGENT_MODEL_CONFIG_PATH))
        models = config.get("models", {})
        provider_map = {}
        provider_enum_map = {
            "siliconflow": ModelProvider.SILICONFLOW,
            "dashscope": ModelProvider.DASHSCOPE,
            "zhipu": ModelProvider.ZHIPU,
            "deepseek": ModelProvider.DEEPSEEK,
        }
        for model_id, m in models.items():
            name = m.get("name", "")
            provider_str = m.get("provider", "siliconflow")
            provider = provider_enum_map.get(provider_str, ModelProvider.SILICONFLOW)
            provider_map[model_id] = provider
            if name:
                provider_map[name] = provider
        _provider_map_cache = provider_map
        return provider_map
    except Exception as e:
        logger.warning(
            "加载模型供应商映射失败，沿用缓存 %s: %s",
            "（当前为空）" if not _provider_map_cache else f"({len(_provider_map_cache)} 项)",
            e,
        )
        return _provider_map_cache or {}


def _build_model_id_to_key() -> dict[str, str]:
    """从 Agent 运行时配置构建 model_id -> model_key 映射。"""
    global _model_id_key_cache
    try:
        config = load_model_config(Path(AGENT_MODEL_CONFIG_PATH))
        models = config.get("models", {})
        mapping = {}
        for model_id, m in models.items():
            name = m.get("name", "")
            if name:
                mapping[model_id] = name
        _model_id_key_cache = mapping
        return mapping
    except Exception as e:
        logger.warning(
            "加载模型 ID 映射失败，沿用缓存 %s: %s",
            "（当前为兜底映射）" if not _model_id_key_cache else f"({len(_model_id_key_cache)} 项)",
            e,
        )
        return _model_id_key_cache or _FALLBACK_MODEL_ID_TO_KEY


def get_model_id_to_key() -> dict[str, str]:
    """获取模型ID到模型Key的映射（支持缓存刷新）"""
    if _model_id_key_cache is None:
        _build_model_id_to_key()
    return _model_id_key_cache or _FALLBACK_MODEL_ID_TO_KEY


def get_model_provider_map() -> dict[str, Any]:
    """获取模型名到Provider的映射（支持缓存刷新）"""
    if _provider_map_cache is None:
        _build_provider_map()
    return _provider_map_cache or {}


def invalidate_model_mapping_cache():
    """刷新模型映射缓存（调用后重建 MODEL_ID_TO_KEY / MODEL_PROVIDER_MAP）"""
    global MODEL_ID_TO_KEY, MODEL_PROVIDER_MAP, MODEL_KEY_TO_ID, _model_id_key_cache, _provider_map_cache
    _model_id_key_cache = None
    _provider_map_cache = None
    MODEL_ID_TO_KEY = _build_model_id_to_key()
    MODEL_PROVIDER_MAP = _build_provider_map()
    MODEL_KEY_TO_ID = {v: k for k, v in MODEL_ID_TO_KEY.items()}
    try:
        from app.utils.aicloud.provider_router import reload_provider_map
        reload_provider_map()
    except Exception:
        pass


# 模型 ID 到模型 Key 的映射（从运行时 YAML 配置动态生成）
MODEL_ID_TO_KEY = _build_model_id_to_key()

# 模型 Key 到模型 ID 的反向映射
MODEL_KEY_TO_ID = {v: k for k, v in MODEL_ID_TO_KEY.items()}

# 模型名称到供应商的映射（从运行时 YAML 配置动态生成）
MODEL_PROVIDER_MAP = _build_provider_map()


def resolve_model_key(model_id_or_key: str) -> str:
    """将模型 ID 或模型 Key 统一转换为模型 Key

    支持两种格式：
    - 模型 ID: "qwen3-8b" (registry 中的 ID)
    - 模型 Key: "Qwen/Qwen3-8B" (API 调用时使用的名称)
    """
    # 如果已经是完整的模型 Key 格式，直接返回
    if "/" in model_id_or_key:
        return model_id_or_key
    # 否则尝试从 ID 映射到 Key
    return MODEL_ID_TO_KEY.get(model_id_or_key, model_id_or_key)


def load_agent_model_config() -> dict[str, Any] | None:
    """从配置文件加载 Agent 模型配置"""
    try:
        if os.path.exists(AGENT_MODEL_CONFIG_PATH):
            config = load_model_config(Path(AGENT_MODEL_CONFIG_PATH))
            logger.info(f"已加载 Agent 模型配置: {AGENT_MODEL_CONFIG_PATH}")
            return config
    except Exception as e:
        logger.warning(f"加载 Agent 模型配置失败: {e}")
    return None


def save_agent_model_config(config: dict[str, Any]) -> bool:
    """保存 Agent 模型配置到文件"""
    try:
        os.makedirs(os.path.dirname(AGENT_MODEL_CONFIG_PATH), exist_ok=True)
        save_model_config(Path(AGENT_MODEL_CONFIG_PATH), config)
        logger.info(f"已保存 Agent 模型配置: {AGENT_MODEL_CONFIG_PATH}")
        return True
    except Exception as e:
        logger.error(f"保存 Agent 模型配置失败: {e}")
        return False


class _NoopLock:
    """空操作锁 — 用于数据库自身已处理并发控制的场景"""
    def acquire(self, blocking=True): return True
    def release(self): pass
    def __enter__(self): return self
    def __exit__(self, *args): pass


class ModelPerformanceTracker:

    DB_PATH = "/tmp/model_performance.db"
    MAX_DB_SIZE_BYTES = 1 * 1024 * 1024
    RETENTION_DAYS = 30

    def __init__(self, db_path: str | None = None, sync_lock_factory=None):
        self.DB_PATH = db_path or self.__class__.DB_PATH
        self._conn = sqlite3.connect(self.DB_PATH, check_same_thread=False)
        self._conn.execute("PRAGMA journal_mode=WAL")
        self._conn.execute("PRAGMA busy_timeout=5000")
        self._write_lock = asyncio.Lock()
        # sync_lock_factory: 可替换的同步锁工厂，默认 threading.Lock
        # 传入 _NoopLock 可跳过锁（适用于数据库自带并发控制的场景）
        self._sync_lock = (sync_lock_factory or threading.Lock)()
        # 跨上下文互斥锁：防止 async 和 sync 同时操作同一 sqlite 连接
        # 任何路径操作数据库前必须获取此锁，确保 asyncio.Lock 和 threading.Lock 互斥
        self._cross_context_lock = threading.Lock()
        self._conn.execute(
            "CREATE TABLE IF NOT EXISTS performance ("
            "model_name TEXT NOT NULL, "
            "task_type TEXT NOT NULL, "
            "success_rate REAL NOT NULL DEFAULT 0.0, "
            "avg_latency REAL NOT NULL DEFAULT 0.0, "
            "total_calls INTEGER NOT NULL DEFAULT 0, "
            "consecutive_failures INTEGER NOT NULL DEFAULT 0, "
            "last_updated REAL NOT NULL, "
            "PRIMARY KEY (model_name, task_type))"
        )
        self._conn.commit()
        self._cleanup()

    def _cleanup(self):
        cutoff = time.time() - self.RETENTION_DAYS * 86400
        self._conn.execute(
            "DELETE FROM performance WHERE last_updated < ?", (cutoff,)
        )
        self._conn.commit()
        try:
            db_size = 0
            cursor = self._conn.execute(
                "SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()"
            )
            row = cursor.fetchone()
            if row:
                db_size = row[0]
            if db_size > self.MAX_DB_SIZE_BYTES:
                self._conn.execute(
                    "DELETE FROM performance WHERE last_updated < ?",
                    (time.time() - 7 * 86400,)
                )
                self._conn.commit()
                self._conn.execute("VACUUM")
        except Exception as e:
            logger.debug(f"模型路由操作失败：{e}")

    async def record_call(self, model: str, task_type: str, success: bool, latency: float):
        # 在线程池中执行，避免 threading.Lock 阻塞事件循环
        await asyncio.to_thread(self._record_call_sync, model, task_type, success, latency)

    def _record_call_sync(self, model: str, task_type: str, success: bool, latency: float):
        """同步版本 record_call（用于非异步上下文，通过 sync_lock 保护）

        跨上下文互斥：与 async record_call 通过 _cross_context_lock 互斥，
        避免 async 和 sync 同时持有 sqlite 连接导致死锁或数据竞争。
        """
        now = time.time()
        with self._cross_context_lock, self._sync_lock:
            cursor = self._conn.execute(
                "SELECT success_rate, avg_latency, total_calls, consecutive_failures "
                "FROM performance WHERE model_name = ? AND task_type = ?",
                (model, task_type),
            )
            row = cursor.fetchone()
            if row:
                old_rate, old_latency, old_calls, old_cf = row
                new_calls = old_calls + 1
                if success:
                    new_successes = int(old_rate * old_calls) + 1
                    new_rate = new_successes / new_calls
                    new_latency = (old_latency * old_calls + latency) / new_calls
                    new_cf = 0
                else:
                    new_rate = (old_rate * old_calls) / new_calls
                    new_latency = (old_latency * old_calls + latency) / new_calls
                    new_cf = old_cf + 1
                self._conn.execute(
                    "UPDATE performance SET success_rate=?, avg_latency=?, "
                    "total_calls=?, consecutive_failures=?, last_updated=? "
                    "WHERE model_name=? AND task_type=?",
                    (new_rate, new_latency, new_calls, new_cf, now, model, task_type),
                )
            else:
                rate = 1.0 if success else 0.0
                cf = 0 if success else 1
                self._conn.execute(
                    "INSERT INTO performance "
                    "(model_name, task_type, success_rate, avg_latency, "
                    "total_calls, consecutive_failures, last_updated) "
                    "VALUES (?, ?, ?, ?, ?, ?, ?)",
                    (model, task_type, rate, latency, 1, cf, now),
                )
            self._conn.commit()

    def get_best_model(self, task_type: str, top_k: int = 3) -> list[str]:
        cursor = self._conn.execute(
            "SELECT model_name, success_rate, avg_latency, total_calls, consecutive_failures "
            "FROM performance WHERE task_type = ? "
            "ORDER BY success_rate DESC, avg_latency ASC LIMIT ?",
            (task_type, top_k),
        )
        rows = cursor.fetchall()
        result = []
        for row in rows:
            name, _rate, _latency, _calls, cf = row
            if cf < 5:
                result.append(name)
        return result

    def get_unified_best_model(
        self,
        task_type: str,
        realtime_metrics: dict[str, "ModelMetrics"],
        top_k: int = 3
    ) -> list[str]:
        """统一选择最佳模型：结合历史数据和实时指标"""
        historical_best = self.get_best_model(task_type, top_k * 2)

        if not historical_best:
            return list(realtime_metrics.keys())[:top_k]

        scored = []
        for model_name in set(historical_best + list(realtime_metrics.keys())):
            historical_score = 0.5
            if model_name in historical_best:
                idx = historical_best.index(model_name)
                historical_score = 1.0 - (idx * 0.2)

            realtime_score = 0.0
            if model_name in realtime_metrics:
                metrics = realtime_metrics[model_name]
                realtime_score = metrics.health_score / 100.0

            combined_score = historical_score * 0.4 + realtime_score * 0.6
            scored.append((combined_score, model_name))

        scored.sort(key=lambda x: x[0], reverse=True)
        return [name for _, name in scored[:top_k]]

    def get_total_records(self) -> int:
        cursor = self._conn.execute("SELECT COUNT(*) FROM performance")
        return cursor.fetchone()[0]

    def close(self):
        self._conn.close()


class LearningRouter:

    EXPLORATION_RATE = 0.2
    DEGRADATION_THRESHOLD = 5

    def __init__(self, tracker: ModelPerformanceTracker | None = None):
        self._tracker = tracker or ModelPerformanceTracker()
        self._degraded_models: dict[str, dict[str, int]] = {}

    def select_model(self, task_type: str, candidate_models: list[str]) -> str:
        if not candidate_models:
            return candidate_models[0] if candidate_models else DEFAULT_FAST_MODEL

        degraded = self._degraded_models.get(task_type, {})
        eligible = []
        degraded_candidates = []
        for m in candidate_models:
            if m in degraded and degraded[m] >= self.DEGRADATION_THRESHOLD:
                degraded_candidates.append(m)
            else:
                eligible.append(m)

        if not eligible:
            eligible = candidate_models
            self._degraded_models.pop(task_type, None)

        best_models = self._tracker.get_best_model(task_type, top_k=len(eligible))
        ranked = []
        for bm in best_models:
            if bm in eligible:
                ranked.append(bm)
        for m in eligible:
            if m not in ranked:
                ranked.append(m)

        if not ranked:  # pragma: no cover - eligible 非空时 ranked 必然非空
            return candidate_models[0]

        if len(ranked) == 1:
            return ranked[0]

        if random.random() < self.EXPLORATION_RATE:
            explorables = ranked[1:]
            if explorables:  # pragma: no branch - ranked 长度 >= 2 时必非空
                return random.choice(explorables)

        return ranked[0]

    def record_call(self, model: str, task_type: str, success: bool, latency: float):
        self._tracker._record_call_sync(model, task_type, success, latency)
        if not success:
            if task_type not in self._degraded_models:
                self._degraded_models[task_type] = {}
            self._degraded_models[task_type][model] = self._degraded_models[task_type].get(model, 0) + 1
        else:
            if task_type in self._degraded_models and model in self._degraded_models[task_type]:
                del self._degraded_models[task_type][model]
                if not self._degraded_models[task_type]:
                    del self._degraded_models[task_type]

    def has_sufficient_data(self) -> bool:
        return self._tracker.get_total_records() > 10


_learning_router: LearningRouter | None = None
_learning_router_lock = asyncio.Lock()


async def get_learning_router() -> LearningRouter:
    global _learning_router
    if _learning_router is None:
        async with _learning_router_lock:
            if _learning_router is None:  # pragma: no branch - 锁内二次判空是并发保护
                _learning_router = LearningRouter()
    return _learning_router


@dataclass
class ModelAssignment:
    """模型分配方案"""
    architect_model: str
    frontend_model: str
    backend_model: str
    reviewer_model: str
    fallback_model: str


@dataclass
class ModelMetrics:
    """模型性能指标"""
    model_name: str
    total_requests: int = 0
    successful_requests: int = 0
    failed_requests: int = 0
    total_latency_ms: float = 0.0
    recent_latencies: deque = field(default_factory=lambda: deque(maxlen=100))
    active_requests: int = 0  # 当前队列深度
    last_error_time: float | None = None
    consecutive_failures: int = 0
    last_success_time: float | None = None

    @property
    def success_rate(self) -> float:
        if self.total_requests == 0:
            return 1.0
        return self.successful_requests / self.total_requests

    @property
    def avg_latency_ms(self) -> float:
        if not self.recent_latencies:
            return 0.0
        return sum(self.recent_latencies) / len(self.recent_latencies)

    @property
    def p95_latency_ms(self) -> float:
        if len(self.recent_latencies) < 5:
            return self.avg_latency_ms
        sorted_latencies = sorted(self.recent_latencies)
        idx = int(len(sorted_latencies) * 0.95)
        return sorted_latencies[min(idx, len(sorted_latencies) - 1)]

    @property
    def health_score(self) -> float:
        """
        计算模型健康分数 (0-100)
        权重：成功率 50%，延迟 30%，队列深度 20%
        """
        # 成功率得分 (0-50)
        success_score = self.success_rate * 50

        # 延迟得分 (0-30) - 延迟越低得分越高
        if self.avg_latency_ms == 0:
            latency_score = 30
        else:
            # 假设 10000ms 为最大可接受延迟
            latency_score = max(0, 30 * (1 - self.avg_latency_ms / 10000))

        # 队列深度得分 (0-20) - 队列越浅得分越高
        max_queue = 20
        queue_score = max(0, 20 * (1 - self.active_requests / max_queue))

        # 连续失败惩罚
        if self.consecutive_failures >= 3:
            return 0  # 熔断

        return success_score + latency_score + queue_score

    def record_success(self, latency_ms: float):
        self.total_requests += 1
        self.successful_requests += 1
        self.total_latency_ms += latency_ms
        self.recent_latencies.append(latency_ms)
        self.active_requests = max(0, self.active_requests - 1)
        self.consecutive_failures = 0
        self.last_success_time = time.time()

    def record_failure(self, error: str = "", latency_ms: float | None = None):
        self.total_requests += 1
        self.failed_requests += 1
        self.active_requests = max(0, self.active_requests - 1)
        self.consecutive_failures += 1
        self.last_error_time = time.time()
        # 失败请求同样有耗时，缺失会让 avg_latency_ms 只反映成功样本
        if latency_ms is not None:
            self.total_latency_ms += latency_ms
            self.recent_latencies.append(latency_ms)
        logger.warning(f"模型 {self.model_name} 请求失败: {error}")

    def start_request(self):
        self.active_requests += 1


class DynamicModelRouter:
    """
    动态模型路由器

    根据以下指标智能路由：
    1. 成功率 (50% 权重)
    2. 平均延迟 (30% 权重)
    3. 队列深度 (20% 权重)

    支持熔断机制：连续失败 3 次自动降级
    """

    # 默认降级链（硬编码兜底）
    DEFAULT_FALLBACK_ORDER: ClassVar[list] = [
        DEFAULT_FAST_MODEL,
        "THUDM/GLM-4-9B-0414",
        DEFAULT_ARCHITECT_MODEL,
    ]

    def __init__(self, persist_path: str | Path | None = None):
        self._metrics: dict[str, ModelMetrics] = {}
        self._lock = asyncio.Lock()
        self._fallback_order = self._load_fallback_chain("default")
        self._persist_path = self._resolve_persist_path(persist_path)
        self._load_persisted_metrics()

    @staticmethod
    def _resolve_persist_path(persist_path: str | Path | None) -> Path | None:
        """健康指标落盘路径。

        进程内 _metrics 会在重启后清空，导致面板把已稳定运行的模型显示为未知。
        默认写入仓库 data/ 下的 sqlite；测试进程不落盘，避免用例间互相污染。
        """
        if persist_path is not None:
            return Path(persist_path)
        explicit = os.getenv("MODEL_HEALTH_DB_PATH")
        if explicit:
            return Path(explicit)
        if os.getenv("PYTEST_CURRENT_TEST") or "pytest" in sys.modules:
            return None
        return Path(__file__).resolve().parents[2] / "data" / "model_health.db"

    def _connect_metrics_db(self) -> sqlite3.Connection:
        path = self._persist_path
        if path is None:  # pragma: no cover - 调用方已判空
            raise RuntimeError("health metrics persistence is disabled")
        path.parent.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(path, timeout=5)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA busy_timeout=5000")
        conn.execute(
            "CREATE TABLE IF NOT EXISTS model_metrics ("
            "model_name TEXT PRIMARY KEY, "
            "total_requests INTEGER NOT NULL DEFAULT 0, "
            "successful_requests INTEGER NOT NULL DEFAULT 0, "
            "failed_requests INTEGER NOT NULL DEFAULT 0, "
            "total_latency_ms REAL NOT NULL DEFAULT 0, "
            "recent_latencies TEXT NOT NULL DEFAULT '[]', "
            "consecutive_failures INTEGER NOT NULL DEFAULT 0, "
            "last_error_time REAL, "
            "last_success_time REAL)"
        )
        conn.commit()
        return conn

    def _load_persisted_metrics(self) -> None:
        if self._persist_path is None:
            return
        try:
            conn = self._connect_metrics_db()
        except (sqlite3.Error, OSError) as exc:
            logger.warning("加载模型健康指标失败: %s", exc)
            return
        try:
            rows = conn.execute(
                "SELECT model_name, total_requests, successful_requests, "
                "failed_requests, total_latency_ms, recent_latencies, "
                "consecutive_failures, last_error_time, last_success_time "
                "FROM model_metrics"
            ).fetchall()
        except (sqlite3.Error, OSError) as exc:
            logger.warning("读取模型健康指标失败: %s", exc)
            rows = []
        finally:
            conn.close()

        for row in rows:
            (
                model_name,
                total_requests,
                successful_requests,
                failed_requests,
                total_latency_ms,
                recent_raw,
                consecutive_failures,
                last_error_time,
                last_success_time,
            ) = row
            metrics = ModelMetrics(model_name=model_name)
            metrics.total_requests = int(total_requests or 0)
            metrics.successful_requests = int(successful_requests or 0)
            metrics.failed_requests = int(failed_requests or 0)
            metrics.total_latency_ms = float(total_latency_ms or 0)
            try:
                metrics.recent_latencies = deque(
                    json.loads(recent_raw or "[]"), maxlen=100
                )
            except (TypeError, ValueError):
                metrics.recent_latencies = deque(maxlen=100)
            metrics.consecutive_failures = int(consecutive_failures or 0)
            metrics.last_error_time = last_error_time
            metrics.last_success_time = last_success_time
            self._metrics[model_name] = metrics

    def _persist_metric(self, metrics: ModelMetrics) -> None:
        if self._persist_path is None:
            return
        try:
            conn = self._connect_metrics_db()
        except (sqlite3.Error, OSError) as exc:
            logger.warning("连接模型健康指标库失败: %s", exc)
            return
        try:
            conn.execute(
                "INSERT INTO model_metrics ("
                "model_name, total_requests, successful_requests, failed_requests, "
                "total_latency_ms, recent_latencies, consecutive_failures, "
                "last_error_time, last_success_time"
                ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) "
                "ON CONFLICT(model_name) DO UPDATE SET "
                "total_requests=excluded.total_requests, "
                "successful_requests=excluded.successful_requests, "
                "failed_requests=excluded.failed_requests, "
                "total_latency_ms=excluded.total_latency_ms, "
                "recent_latencies=excluded.recent_latencies, "
                "consecutive_failures=excluded.consecutive_failures, "
                "last_error_time=excluded.last_error_time, "
                "last_success_time=excluded.last_success_time",
                (
                    metrics.model_name,
                    metrics.total_requests,
                    metrics.successful_requests,
                    metrics.failed_requests,
                    metrics.total_latency_ms,
                    json.dumps(list(metrics.recent_latencies)),
                    metrics.consecutive_failures,
                    metrics.last_error_time,
                    metrics.last_success_time,
                ),
            )
            conn.commit()
        except (sqlite3.Error, OSError) as exc:
            logger.warning("保存模型健康指标失败: %s", exc)
        finally:
            conn.close()

    def _load_fallback_chain(self, chain_name: str = "default") -> list[str]:
        """从配置文件加载降级链（v3.0: 统一为 fallback_chain）"""
        config = load_agent_model_config()
        if config:
            # v3.0 格式：直接用 fallback_chain
            if "fallback_chain" in config:
                chain = config["fallback_chain"]
                if chain:
                    resolved = _dedupe_preserve_order([resolve_model_key(m) for m in chain])
                    logger.info(f"已从配置加载降级链: {resolved}")
                    return resolved
            # v2.0 兼容：fallback_chains.default
            if "fallback_chains" in config:
                chain = config["fallback_chains"].get(chain_name, [])
                if chain:
                    resolved = _dedupe_preserve_order([resolve_model_key(m) for m in chain])
                    logger.info(f"已从配置加载降级链 '{chain_name}': {resolved}")
                    return resolved

        # DEFAULT_FALLBACK_ORDER 中 architect 与 fast 可能是同一模型，去重避免降级链首尾重复
        deduped = _dedupe_preserve_order(self.DEFAULT_FALLBACK_ORDER)
        logger.info(f"使用默认降级链 '{chain_name}': {deduped}")
        return deduped

    def reload_fallback_chain(self, chain_name: str = "default"):
        """重新加载降级链"""
        self._fallback_order = self._load_fallback_chain(chain_name)

    def get_or_create_metrics(self, model_name: str) -> ModelMetrics:
        """获取或创建模型指标（线程安全）"""
        if model_name not in self._metrics:
            self._metrics[model_name] = ModelMetrics(model_name=model_name)
        return self._metrics[model_name]

    async def record_call(self, model_name: str, success: bool, latency_ms: float, error: str = ""):
        """记录模型调用结果"""
        async with self._lock:
            metrics = self.get_or_create_metrics(model_name)
            if success:
                metrics.record_success(latency_ms)
            else:
                metrics.record_failure(error, latency_ms)
            await asyncio.to_thread(self._persist_metric, metrics)

    async def start_call(self, model_name: str):
        """标记模型开始处理请求"""
        async with self._lock:
            metrics = self.get_or_create_metrics(model_name)
            metrics.start_request()

    async def get_best_model(self, candidate_models: list[str], task_type: str = "general") -> str:
        """
        从候选模型中选择最佳模型

        Args:
            candidate_models: 候选模型列表
            task_type: 任务类型（用于日志）

        Returns:
            最佳模型名称
        """
        if not candidate_models:
            return self._fallback_order[0]

        async with self._lock:
            # 过滤熔断的模型
            healthy_models = []
            for model_name in candidate_models:
                metrics = self.get_or_create_metrics(model_name)
                if metrics.consecutive_failures < 3:
                    healthy_models.append(model_name)

            if not healthy_models:
                # 所有模型都熔断，尝试降级链中第一个健康的模型
                for fallback in self._fallback_order:
                    fb_metrics = self.get_or_create_metrics(fallback)
                    if fb_metrics.consecutive_failures < 3:
                        logger.warning(f"所有候选模型熔断，使用降级模型: {fallback}")
                        return fallback
                # 降级链也全部熔断，返回第一个降级模型（强制重试）
                logger.error(f"所有候选和降级模型都已熔断，强制使用: {self._fallback_order[0]}")
                return self._fallback_order[0]

            # 选择健康分数最高的模型
            best_model = max(
                healthy_models,
                key=lambda m: self.get_or_create_metrics(m).health_score
            )

            best_metrics = self.get_or_create_metrics(best_model)
            logger.info(
                f"动态路由 [{task_type}]: {best_model} "
                f"(健康分={best_metrics.health_score:.1f}, "
                f"成功率={best_metrics.success_rate:.1%}, "
                f"延迟={best_metrics.avg_latency_ms:.0f}ms, "
                f"队列={best_metrics.active_requests})"
            )

            return best_model

    async def get_model_health_report(self) -> dict[str, dict]:
        """获取所有模型的健康报告"""
        async with self._lock:
            report = {}
            for name, metrics in self._metrics.items():
                if metrics.total_requests == 0:
                    status = "unknown"
                elif metrics.consecutive_failures >= 3 or metrics.health_score < 50:
                    status = "circuit_breaker"
                elif metrics.health_score >= 80:
                    status = "healthy"
                else:
                    status = "degraded"
                sample_size = len(metrics.recent_latencies)
                report[name] = {
                    "health_score": round(metrics.health_score, 2),
                    "success_rate": round(metrics.success_rate, 4),
                    "avg_latency_ms": round(metrics.avg_latency_ms, 2),
                    "p95_latency_ms": round(metrics.p95_latency_ms, 2),
                    "p95_is_estimated": sample_size < 5,
                    "sample_size": sample_size,
                    "total_requests": metrics.total_requests,
                    "active_requests": metrics.active_requests,
                    "consecutive_failures": metrics.consecutive_failures,
                    "status": status,
                }
            return report

    async def reset_metrics(self, model_name: str | None = None):
        """重置指标"""
        async with self._lock:
            if model_name:
                if model_name in self._metrics:  # pragma: no branch - async with 内 false arc 不记录
                    del self._metrics[model_name]
            else:
                self._metrics.clear()
            await asyncio.to_thread(self._delete_persisted_metrics, model_name)

    def _delete_persisted_metrics(self, model_name: str | None) -> None:
        if self._persist_path is None:
            return
        try:
            conn = self._connect_metrics_db()
        except (sqlite3.Error, OSError) as exc:
            logger.warning("连接模型健康指标库失败: %s", exc)
            return
        try:
            if model_name:
                conn.execute("DELETE FROM model_metrics WHERE model_name = ?", (model_name,))
            else:
                conn.execute("DELETE FROM model_metrics")
            conn.commit()
        except (sqlite3.Error, OSError) as exc:
            logger.warning("删除模型健康指标失败: %s", exc)
        finally:
            conn.close()

    def get_assignment(self, complexity=None) -> ModelAssignment:
        """获取模型分配（不再依赖复杂度，直接读取 roles 配置）"""
        static_assignment = _load_roles_assignment()
        return self._apply_circuit_breaker(static_assignment)

    def _apply_circuit_breaker(self, assignment: "ModelAssignment") -> "ModelAssignment":
        """熔断降级：连续失败 ≥ 2 次的模型自动用 fallback_model 替代"""
        fallback = assignment.fallback_model
        circuit_broken = []
        for role in ("architect_model", "frontend_model", "backend_model", "reviewer_model"):
            model = getattr(assignment, role)
            metrics = self.get_or_create_metrics(model)
            if metrics.consecutive_failures >= 2 and model != fallback:
                setattr(assignment, role, fallback)
                circuit_broken.append(f"{role}: {model} -> {fallback}")
        if circuit_broken:
            logger.warning(f"熔断降级触发: {circuit_broken}")
        return assignment

    async def get_assignment_with_learning(
        self, complexity=None, learning_router: LearningRouter | None = None
    ) -> ModelAssignment:
        """获取模型分配（带学习路由，不再依赖复杂度）"""
        static_assignment = _load_roles_assignment()
        if learning_router is None:
            learning_router = await get_learning_router()
        if not learning_router.has_sufficient_data():
            return self._apply_circuit_breaker(static_assignment)
        task_types = [
            ("architect", static_assignment.architect_model),
            ("frontend", static_assignment.frontend_model),
            ("backend", static_assignment.backend_model),
            ("reviewer", static_assignment.reviewer_model),
            ("fallback", static_assignment.fallback_model),
        ]
        all_models = [m for _, m in task_types]
        selected = {}
        for task_type, _static_model in task_types:
            chosen = learning_router.select_model(task_type, all_models)
            selected[task_type] = chosen
        result = ModelAssignment(
            architect_model=selected["architect"],
            frontend_model=selected["frontend"],
            backend_model=selected["backend"],
            reviewer_model=selected["reviewer"],
            fallback_model=selected["fallback"],
        )
        return self._apply_circuit_breaker(result)


# 全局单例
_dynamic_router: DynamicModelRouter | None = None
_router_lock = asyncio.Lock()


async def get_dynamic_router() -> DynamicModelRouter:
    """获取动态路由器单例"""
    global _dynamic_router
    if _dynamic_router is None:
        async with _router_lock:
            if _dynamic_router is None:  # pragma: no branch - 锁内二次判空是并发保护
                _dynamic_router = DynamicModelRouter()
    return _dynamic_router


def get_dynamic_router_sync() -> DynamicModelRouter:
    """同步获取路由器单例，供非 async 的配置刷新路径使用。"""
    global _dynamic_router
    if _dynamic_router is None:
        _dynamic_router = DynamicModelRouter()
    return _dynamic_router


# ==================== 向后兼容别名 ====================

# ModelAssignment 已在文件顶部定义

# LayeredModelRouter 是 DynamicModelRouter 的别名
LayeredModelRouter = DynamicModelRouter


class _LayeredModelRouterCompat:
    """兼容旧版按项目复杂度读取角色模型分配的接口。"""

    _config_loaded = False
    _cached_assignments: dict[str, ModelAssignment] | None = None

    @classmethod
    def get_assignment(cls, complexity) -> ModelAssignment:
        from app.agent.complexity import ProjectComplexity

        if not cls._config_loaded:
            config = load_agent_model_config() or {}
            assignments = config.get("assignments", {})
            defaults = ModelAssignment(
                architect_model=DEFAULT_ARCHITECT_MODEL,
                frontend_model=DEFAULT_FAST_MODEL,
                backend_model=DEFAULT_CODE_MODEL,
                reviewer_model=DEFAULT_ARCHITECT_MODEL,
                fallback_model=DEFAULT_FAST_MODEL,
            )
            parsed: dict[str, ModelAssignment] = {}
            for level in ProjectComplexity:
                raw = assignments.get(level.name, assignments.get(level.value, {}))
                parsed[level.value] = ModelAssignment(
                    **{field_name: resolve_model_key(raw.get(field_name, getattr(defaults, field_name)))
                       for field_name in (
                           "architect_model", "frontend_model", "backend_model",
                           "reviewer_model", "fallback_model",
                       )}
                )
            cls._cached_assignments = parsed
            cls._config_loaded = True

        level = getattr(complexity, "value", str(complexity)).lower()
        if level == ProjectComplexity.ENTERPRISE.value:
            level = ProjectComplexity.LARGE.value
        return cls._cached_assignments[level]

    @classmethod
    def reload_config(cls):
        cls._config_loaded = False
        cls._cached_assignments = None


@dataclass
class RoutingConfig:
    """路由配置"""
    system_overload_threshold: float = 0.8  # 系统过载阈值
    model_load_weight: float = 0.6          # 模型负载权重
    system_load_weight: float = 0.4         # 系统负载权重
    max_concurrent_requests: int = 100      # 最大并发请求数（可配置）
    enable_health_aware_routing: bool = False  # 是否启用健康感知路由（默认关闭）


# ==================== 角色模型分配（五角色配置） ====================

# 默认角色分配（硬编码兜底）
_DEFAULT_ROLES = {
    "architect": DEFAULT_ARCHITECT_MODEL,
    "frontend": "qwen2.5-7b",
    "backend": DEFAULT_CODE_MODEL,
    "reviewer": "glm-z1-9b",
    "fallback": "glm-z1-9b",
}

_roles_cache: dict[str, str] | None = None


def _load_roles_assignment() -> ModelAssignment:
    """从配置文件加载角色模型分配（v3.0 简化格式）"""
    global _roles_cache
    if _roles_cache is not None:
        return ModelAssignment(
            architect_model=_roles_cache["architect"],
            frontend_model=_roles_cache["frontend"],
            backend_model=_roles_cache["backend"],
            reviewer_model=_roles_cache["reviewer"],
            fallback_model=_roles_cache["fallback"],
        )

    config = load_agent_model_config()
    if config and "roles" in config:
        raw = config["roles"]
        roles = {}
        for role, model_id in raw.items():
            roles[role] = resolve_model_key(model_id)
        # 用默认值补全缺失字段
        for key, default_val in _DEFAULT_ROLES.items():
            if key not in roles:
                roles[key] = default_val
        _roles_cache = roles
        logger.info(f"已从配置加载角色模型分配: {roles}")
        return ModelAssignment(
            architect_model=roles["architect"],
            frontend_model=roles["frontend"],
            backend_model=roles["backend"],
            reviewer_model=roles["reviewer"],
            fallback_model=roles["fallback"],
        )

    # 配置文件不存在或格式不对，使用硬编码默认值
    _roles_cache = _DEFAULT_ROLES.copy()
    return ModelAssignment(**{k + "_model": v for k, v in _DEFAULT_ROLES.items()})


def reload_roles_config():
    """重新加载角色配置"""
    global _roles_cache
    _roles_cache = None
    invalidate_model_mapping_cache()
    return _load_roles_assignment()


async def get_best_model_with_health_awareness(
    candidate_models: list[str],
    task_type: str = "general",
    routing_config: RoutingConfig | None = None
) -> str:
    """
    带健康感知的模型选择

    Callers should set RoutingConfig(enable_health_aware_routing=True) to activate.
    """
    if not candidate_models:
        return DEFAULT_FAST_MODEL

    config = routing_config or RoutingConfig()

    # 如果未启用健康感知路由，使用传统方式
    if not config.enable_health_aware_routing:
        router = await get_dynamic_router()
        return await router.get_best_model(candidate_models, task_type)

    # 获取系统负载快照
    snapshot = await system_load_monitor.get_load_snapshot()

    # 检查系统是否过载
    if system_load_monitor.is_system_overloaded(config.system_overload_threshold):
        logger.warning(f"系统过载，启用降级策略: {snapshot}")
        # 选择负载最轻的模型
        best_model = min(
            candidate_models,
            key=lambda m: system_load_monitor.get_model_load_score(m)
        )
        logger.info(f"健康感知路由: 选择降级模型 {best_model} (系统过载)")
        return best_model

    # 正常情况：结合模型健康和系统负载评分
    router = await get_dynamic_router()
    healthy_models = []

    for model_name in candidate_models:
        metrics = router.get_or_create_metrics(model_name)
        if metrics.consecutive_failures < 3:  # 未熔断
            healthy_models.append(model_name)

    if not healthy_models:
        return DEFAULT_FAST_MODEL

    # 计算综合评分
    def calculate_comprehensive_score(model_name: str) -> float:
        # 模型健康评分 (0-100)
        metrics = router.get_or_create_metrics(model_name)
        model_health_score = metrics.health_score / 100.0

        # 系统负载评分 (0-1, 越低越好)
        system_load_score = system_load_monitor.get_model_load_score(model_name)

        # 综合评分 = 模型健康 * 权重 + (1 - 系统负载) * 权重
        return (
            model_health_score * config.model_load_weight +
            (1.0 - system_load_score) * config.system_load_weight
        )


    best_model = max(healthy_models, key=calculate_comprehensive_score)
    logger.info(f"健康感知路由 [{task_type}]: {best_model}")
    return best_model


# ==================== get_model_config 工具函数 ====================

# SiliconFlow 模型上下文窗口映射（来源：模型广场页面手动维护）
# 当 API 支持返回 context_length 后可自动同步，当前为静态映射
# 特殊模型（语音/图像/视频）无传统上下文概念，不在此映射中
MODEL_CONTEXT_LENGTHS: dict[str, int] = {
    # Qwen 系列
    "Qwen/Qwen3.5-4B": 256 * 1024,       # 256k
    DEFAULT_FAST_MODEL: 128 * 1024,       # 128k
    "Qwen/Qwen2.5-7B-Instruct": 32 * 1024,  # 32k
    "Qwen/Qwen2.5-Coder-32B-Instruct": 32 * 1024,
    "Qwen/Qwen2.5-72B-Instruct": 32 * 1024,
    "Qwen/QVQ-72B-Preview": 32 * 1024,
    # DeepSeek 系列
    DEFAULT_REASONING_MODEL: 128 * 1024,  # 128k
    "deepseek-ai/DeepSeek-OCR": 8 * 1024,                  # 8k
    "deepseek-ai/DeepSeek-R1": 64 * 1024,
    # GLM 系列
    DEFAULT_ARCHITECT_MODEL: 128 * 1024,   # 128k
    "THUDM/GLM-4-9B-0414": 32 * 1024,     # 32k
    # Embedding / Reranker（无传统上下文，按最大输入估算）
    "BAAI/bge-m3": 8 * 1024,                          # 8k
    "BAAI/bge-reranker-v2-m3": 8 * 1024,              # 8k
    "BAAI/bge-large-zh-v1.5": 512,                    # 0.5k
    # 翻译模型
    "tencent/Hunyuan-MT-7B": 32 * 1024,   # 32k
    # 特殊模型（语音/图像/视频）不在此映射中，使用默认值
    # Kwai-Kolors/Kolors          - 文生图，无上下文概念
    # FunAudioLLM/SenseVoiceSmall  - 语音识别
    # XingChenAGI/XingChenASR-V3.2 - 语音识别
}

# 安全默认值
_DEFAULT_CONTEXT_LENGTH = 32768
_DEFAULT_MAX_OUTPUT = 4096
_RESERVE_INPUT_RATIO = 0.25  # 输入预留 25% 上下文


def get_context_length(model_name: str, api_key_token: str | None = None) -> int:
    """获取模型上下文窗口长度（token）

    优先级：
    1. 用户自定义配置（如果提供了 api_key_token）
    2. 配置文件 model_context_lengths（管理员全局配置）
    3. 代码内置 MODEL_CONTEXT_LENGTHS
    4. 动态供应商
    5. 自定义供应商（用户自接入 API Key）
    6. 默认值 32768

    Args:
        model_name: 模型名称
        api_key_token: API Key Token（可选），如果提供则优先查该 Token 的自定义配置
    """
    # 用户自定义配置（通过 api_key_token 查找）
    if api_key_token:
        try:
            from app.services.apikey_manager import get_apikey_manager
            apikey_manager = get_apikey_manager()
            context_lengths = apikey_manager.get_context_lengths_by_token(api_key_token)
            if context_lengths and model_name in context_lengths:
                val = context_lengths[model_name]
                if val and val > 0:
                    return int(val)
        except Exception as e:
            logger.debug(f"模型路由操作失败：{e}")

    # 配置文件（管理员全局配置）
    config = load_agent_model_config()
    if config and "model_context_lengths" in config:
        val = config["model_context_lengths"].get(model_name)
        if val and val > 0:
            return int(val)
    # 代码内置映射
    if model_name in MODEL_CONTEXT_LENGTHS:
        return MODEL_CONTEXT_LENGTHS[model_name]
    # 动态供应商
    try:
        from app.utils.aicloud.dynamic_provider import get_dynamic_provider_manager
        from app.utils.logging import get_user_id
        manager = get_dynamic_provider_manager()
        dp = manager.get_by_model(model_name, get_user_id() or "")
        if dp:
            for m in dp.models:
                if m.id == model_name and m.context_length > 0:
                    return m.context_length
    except Exception as e:
        logger.debug(f"模型路由操作失败：{e}")
    # 自定义供应商（用户自接入 API Key）
    try:
        from app.services.custom_provider_manager import get_custom_provider_manager
        cp_manager = get_custom_provider_manager()
        for provider in cp_manager.providers.values():
            if not provider.enabled:
                continue
            for m in provider.models:
                if m.id == model_name and m.context_length > 0:
                    return m.context_length
    except Exception as e:
        logger.debug(f"模型路由操作失败：{e}")
    return _DEFAULT_CONTEXT_LENGTH


def get_max_output_tokens(model_name: str, reserve_for_input: int = 0, api_key_token: str | None = None) -> int:
    """计算模型最大输出 token 数

    Args:
        model_name: 模型名称
        reserve_for_input: 预留给输入的 token 数，0 则按比例自动计算
        api_key_token: API Key Token（可选）

    Returns:
        建议的最大输出 token 数
    """
    ctx = get_context_length(model_name, api_key_token)
    if reserve_for_input > 0:
        max_out = ctx - reserve_for_input
    else:
        max_out = int(ctx * (1 - _RESERVE_INPUT_RATIO))
    # 不超过模型能力，不低于最小值
    return max(1024, min(max_out, ctx))


def get_model_config(model_name: str, task_type: str = "generate", api_key_token: str | None = None) -> dict[str, Any]:
    """获取模型的最佳配置参数（自动适配上下文窗口）

    Args:
        model_name: 模型名称
        task_type: 任务类型
        api_key_token: API Key Token（可选）
    """
    ctx_len = get_context_length(model_name, api_key_token)
    max_out = get_max_output_tokens(model_name, api_key_token=api_key_token)

    # 动态计算 max_tokens：按上下文窗口大小分级
    # - 小上下文 (<=32K)：取 max_out 的 25%，下限 4096，上限 8192
    # - 中上下文 (32K-64K)：取 max_out 的 20%，下限 6144，上限 12288
    # - 大上下文 (>64K)：取 max_out 的 15%，下限 8192，上限 16384
    if ctx_len <= 32768:
        dynamic_max_tokens = max(4096, min(8192, int(max_out * 0.25)))
    elif ctx_len <= 65536:
        dynamic_max_tokens = max(6144, min(12288, int(max_out * 0.20)))
    else:
        dynamic_max_tokens = max(8192, min(16384, int(max_out * 0.15)))

    # 动态计算 thinking_budget：从配置读取 thinking_ratio，支持按模型覆盖
    config = load_agent_model_config()
    models_config = config.get("models", {}) if config else {}
    global_ratio = config.get("global_thinking_ratio", 0.5) if config else 0.5

    # 解析模型 ID 到 Key，用于查找配置
    model_key = resolve_model_key(model_name)
    model_id = MODEL_KEY_TO_ID.get(model_key, model_name)

    # 优先用模型配置中的 thinking_ratio，否则用全局默认值
    model_cfg = models_config.get(model_id, {})
    thinking_ratio = model_cfg.get("thinking_ratio", global_ratio)

    # thinking_ratio=0 表示禁用思考，否则按比例计算
    if thinking_ratio > 0:
        dynamic_thinking_budget = max(2048, int(dynamic_max_tokens * thinking_ratio))
    else:
        dynamic_thinking_budget = 0

    # 从统一配置读取模型参数，不再硬编码
    model_cfg = models_config.get(model_id, {})
    if not model_cfg:
        model_cfg = models_config.get(model_key, {})

    # 成本单价：MODEL_REGISTRY 是唯一数据源（YAML 无 cost 字段），供
    # LLMClient._record_usage 计算 cost_usd；原实现缺该键使成本恒 0（LC1）。
    from app.utils.aicloud.model_registry import MODEL_REGISTRY
    registry_entry = MODEL_REGISTRY.get(model_id)
    cost_per_1m_input = registry_entry.cost_per_1m_input if registry_entry else 0.0
    cost_per_1m_output = registry_entry.cost_per_1m_output if registry_entry else 0.0

    return {
        "temperature": model_cfg.get("temperature", 0.7),
        "max_tokens": model_cfg.get("max_tokens", dynamic_max_tokens),
        "thinking_budget": model_cfg.get("thinking_budget", dynamic_thinking_budget),
        "context_length": ctx_len,
        "timeout": model_cfg.get("timeout", 300),
        "cost_per_1m_input": cost_per_1m_input,
        "cost_per_1m_output": cost_per_1m_output,
    }


# 为 DynamicModelRouter 添加 get_model_config 类方法（向后兼容）
DynamicModelRouter.get_model_config = staticmethod(get_model_config)
DynamicModelRouter.get_context_length = staticmethod(get_context_length)
DynamicModelRouter.get_max_output_tokens = staticmethod(get_max_output_tokens)
LayeredModelRouter.get_model_config = staticmethod(get_model_config)
LayeredModelRouter.get_context_length = staticmethod(get_context_length)
LayeredModelRouter.get_max_output_tokens = staticmethod(get_max_output_tokens)
