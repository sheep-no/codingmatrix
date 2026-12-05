"""
统一模型配置管理器

设计理念：
1. 简单直观 - 一个配置文件管理所有模型
2. 易于扩展 - 添加新模型只需一行配置
3. 自动适配 - 从供应商自动发现模型
4. 热更新 - 修改配置立即生效

配置文件格式为 YAML，包含 `providers`、`models` 和 `agent` 三个顶层区块。
"""

import logging
import os
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from typing import Any, Dict, List, Optional

from app.utils.model_config_io import load_model_config, save_model_config

logger = logging.getLogger(__name__)

CONFIG_PATH = Path(__file__).parent.parent.parent / "data" / "unified_model_config.yaml"


@dataclass
class ModelConfig:
    """模型配置"""
    id: str                              # 模型 ID (简短)
    name: str                            # API 模型名
    display_name: str                    # 显示名称
    provider: str                        # 供应商 ID
    model_type: str = "chat"             # 类型: chat/embedding/image/vision/audio
    context_length: int = 32768          # 上下文长度
    max_output: int = 8192               # 最大输出
    temperature: float = 0.7             # 温度
    timeout: int = 300                   # 超时(秒)
    is_reasoning: bool = False           # 是否推理模型
    thinking_ratio: float = 0.0          # 思考比例
    speed: float = 1.0                   # 速度等级 (1=正常, >1=快, <1=慢)
    enabled: bool = True                 # 是否启用
    tags: List[str] = field(default_factory=list)


@dataclass
class ProviderConfig:
    """供应商配置"""
    id: str
    name: str
    api_key: str = ""
    base_url: str = ""
    enabled: bool = True


@dataclass
class AgentConfig:
    """Agent 配置"""
    roles: Dict[str, str] = field(default_factory=lambda: {
        "architect": "qwen3-8b",
        "frontend": "deepseek-r1",
        "backend": "nex-n2-pro",
        "reviewer": "glm-z1-9b",
        "fallback": "qwen3-8b"
    })
    fallback_chain: List[str] = field(default_factory=lambda: ["qwen3-8b", "glm-z1-9b"])


class ModelConfigManager:
    """统一模型配置管理器"""
    
    def __init__(self, config_path: Optional[str] = None):
        self.config_path = Path(config_path) if config_path else CONFIG_PATH
        self._models: Dict[str, ModelConfig] = {}
        self._providers: Dict[str, ProviderConfig] = {}
        self._agent_config = AgentConfig()
        self._defaults: Dict[str, str] = {}
        self._load_config()
    
    def _load_config(self):
        """加载配置"""
        try:
            if self.config_path.exists():
                data = load_model_config(self.config_path)
                self._parse_config(data)
                logger.info(f"已加载模型配置: {self.config_path}")
            else:
                logger.info("配置文件不存在，使用默认配置")
                self._init_default_config()
        except Exception as e:
            logger.error(f"加载配置失败: {e}")
            # 文件损坏时先备份再回退默认配置，避免后续 save_config 全量覆盖
            # 导致管理员此前的配置永久丢失
            self._backup_corrupt_config()
            self._init_default_config()

    def _backup_corrupt_config(self) -> None:
        """将无法解析的配置文件改名备份，保留恢复可能"""
        try:
            if not self.config_path.exists():
                return
            backup_path = self.config_path.with_name(
                f"{self.config_path.name}.corrupt.{datetime.now():%Y%m%d%H%M%S}"
            )
            self.config_path.replace(backup_path)
            logger.warning(f"模型配置损坏，已备份至: {backup_path}")
        except Exception as e:
            logger.error(f"备份损坏配置失败: {e}")
    
    def _parse_config(self, data: Dict):
        """解析配置"""
        # 解析供应商
        for pid, pdata in data.get("providers", {}).items():
            self._providers[pid] = ProviderConfig(
                id=pid,
                name=pdata.get("name", pid),
                api_key=pdata.get("api_key", ""),
                base_url=pdata.get("base_url", ""),
                enabled=pdata.get("enabled", True)
            )
        
        # 解析模型
        for mid, mdata in data.get("models", {}).items():
            self._models[mid] = ModelConfig(
                id=mid,
                name=mdata.get("name", ""),
                display_name=mdata.get("display_name", mid),
                provider=mdata.get("provider", "siliconflow"),
                model_type=mdata.get("type", "chat"),
                context_length=mdata.get("context_length", 32768),
                max_output=mdata.get("max_output", 8192),
                temperature=mdata.get("temperature", 0.7),
                timeout=mdata.get("timeout", 300),
                is_reasoning=mdata.get("is_reasoning", False),
                thinking_ratio=mdata.get("thinking_ratio", 0.0),
                speed=mdata.get("speed", 1.0),
                enabled=mdata.get("enabled", True),
                tags=mdata.get("tags", [])
            )
        
        # 解析 Agent 配置
        agent_data = data.get("agent", {})
        self._agent_config = AgentConfig(
            roles=agent_data.get("roles", self._agent_config.roles),
            fallback_chain=agent_data.get("fallback_chain", self._agent_config.fallback_chain)
        )

        # 保留按用途声明的默认模型，供 app.utils.model_defaults 读取
        defaults = data.get("defaults")
        self._defaults = dict(defaults) if isinstance(defaults, dict) else {}
    
    def _init_default_config(self):
        """初始化默认配置"""
        self._providers["siliconflow"] = ProviderConfig(
            id="siliconflow",
            name="SiliconFlow",
            base_url="https://api.siliconflow.cn/v1"
        )
        
        # 添加默认模型
        default_models = [
            ModelConfig(id="qwen3-8b", name="Qwen/Qwen3-8B", display_name="Qwen3 8B", 
                       provider="siliconflow", context_length=131072, tags=["通用"]),
            ModelConfig(id="deepseek-r1", name="deepseek-ai/DeepSeek-R1-0528-Qwen3-8B", 
                       display_name="DeepSeek R1", provider="siliconflow", 
                       is_reasoning=True, context_length=131072, tags=["推理"]),
            ModelConfig(id="glm-z1-9b", name="THUDM/GLM-Z1-9B-0414", display_name="GLM Z1 9B",
                       provider="siliconflow", context_length=131072, tags=["评测"]),
        ]
        for m in default_models:
            self._models[m.id] = m
    
    def save_config(self):
        """保存 YAML 配置，并同步到 Agent 运行时 YAML 配置。"""
        try:
            data = {
                "version": "5.0",
                "description": "统一模型配置",
                "last_updated": datetime.now().isoformat(),
                "providers": {
                    pid: {
                        "name": p.name,
                        "api_key": p.api_key,
                        "base_url": p.base_url,
                        "enabled": p.enabled
                    }
                    for pid, p in self._providers.items()
                },
                "models": {
                    mid: {
                        "name": m.name,
                        "display_name": m.display_name,
                        "provider": m.provider,
                        "type": m.model_type,
                        "context_length": m.context_length,
                        "max_output": m.max_output,
                        "temperature": m.temperature,
                        "timeout": m.timeout,
                        "is_reasoning": m.is_reasoning,
                        "thinking_ratio": m.thinking_ratio,
                        "speed": m.speed,
                        "enabled": m.enabled,
                        "tags": m.tags
                    }
                    for mid, m in self._models.items()
                },
                "agent": {
                    "roles": self._agent_config.roles,
                    "fallback_chain": self._agent_config.fallback_chain
                },
                "defaults": self._defaults,
            }
            
            os.makedirs(self.config_path.parent, exist_ok=True)
            save_model_config(self.config_path, data)
            
            logger.info(f"已保存模型配置: {self.config_path}")
            
            # 同步到 Agent 运行时读取的派生配置文件。
            # 同步失败会让管理面与运行面漂移（界面显示新配置、运行时仍用旧配置），
            # 必须向上返回失败，不能仅记日志后继续报告保存成功。
            if not self._sync_to_agent_config(data):
                logger.error("Agent 运行面配置同步失败，管理面与运行面可能不一致")
                return False
            self._refresh_runtime_config()
            return True
        except Exception as e:
            logger.error(f"保存配置失败: {e}")
            return False
    
    def _sync_to_agent_config(self, unified_data: Dict) -> bool:
        """将管理面配置同步为 Agent 运行时配置，返回是否成功。"""
        agent_config_path = self.config_path.parent / "agent_model_config.yaml"
        try:
            # 保留运行时专用字段，模型和角色字段以管理面配置为准。
            existing = {}
            if agent_config_path.exists():
                existing = load_model_config(agent_config_path)
            
            # 构建 models 部分
            synced_models = {}
            for mid, m in unified_data.get("models", {}).items():
                synced_models[mid] = {
                    "name": m["name"],
                    "display_name": m.get("display_name", mid),
                    "provider": m.get("provider", "siliconflow"),
                    "type": m.get("type", "chat"),
                    "is_reasoning": m.get("is_reasoning", False),
                    "context_length": m.get("context_length", 32768),
                    "max_output": m.get("max_output", 8192),
                    "max_tokens": m.get("max_output", 8192),
                    "thinking_ratio": m.get("thinking_ratio", 0.0),
                    "temperature": m.get("temperature", 0.7),
                    "timeout": m.get("timeout", 300),
                    "speed": m.get("speed", 1.0)
                }
            
            agent_config = {
                "version": "5.0",
                "description": "统一模型配置 - 由 unified_model_config.yaml 自动同步",
                "last_updated": unified_data.get("last_updated", ""),
                "models": synced_models,
                "roles": unified_data.get("agent", {}).get("roles", existing.get("roles", {})),
                "fallback_chain": unified_data.get("agent", {}).get("fallback_chain", existing.get("fallback_chain", [])),
                "error_type_models": existing.get("error_type_models", {}),
                "settings": existing.get("settings", {}),
                "cross_validation": existing.get("cross_validation", {}),
                "model_context_lengths": existing.get("model_context_lengths", {})
            }
            
            os.makedirs(agent_config_path.parent, exist_ok=True)
            save_model_config(agent_config_path, agent_config)
            
            logger.info(f"已同步 Agent 模型配置: {agent_config_path}")
            return True
        except Exception as e:
            logger.error(f"同步 Agent 配置失败: {e}")
            return False

    @staticmethod
    def _refresh_runtime_config():
        """刷新已加载的 Agent 模型映射、角色和降级链。"""
        try:
            from app.agent.dynamic_model_router import (
                get_dynamic_router_sync,
                invalidate_model_mapping_cache,
                reload_roles_config,
            )
            invalidate_model_mapping_cache()
            reload_roles_config()
            get_dynamic_router_sync().reload_fallback_chain()
        except Exception as e:
            logger.warning(f"刷新 Agent 运行时模型配置失败: {e}")
    
    # ==================== 模型管理 ====================
    
    def get_model(self, model_id: str) -> Optional[ModelConfig]:
        """获取模型配置"""
        return self._models.get(model_id)
    
    def get_all_models(self, enabled_only: bool = False) -> List[ModelConfig]:
        """获取所有模型"""
        models = list(self._models.values())
        if enabled_only:
            models = [m for m in models if m.enabled]
        return sorted(models, key=lambda m: m.id)
    
    def add_model(self, model: ModelConfig) -> bool:
        """添加模型"""
        self._models[model.id] = model
        return self.save_config()
    
    def update_model(self, model_id: str, updates: Dict[str, Any]) -> bool:
        """更新模型配置"""
        model = self._models.get(model_id)
        if not model:
            return False

        self._apply_updates(model, updates)
        return self.save_config()

    @staticmethod
    def _apply_updates(target: Any, updates: Dict[str, Any]) -> None:
        """把 updates 应用到配置对象，忽略对 id 的修改。

        id 是对象在 _models/_providers 字典中的键，允许改写会让键与对象
        自带的 id 不一致，故一并忽略。
        """
        for key, value in updates.items():
            if key == "id":
                logger.warning("忽略对配置 id 字段的修改请求")
                continue
            if hasattr(target, key):
                setattr(target, key, value)
    
    def delete_model(self, model_id: str) -> bool:
        """删除模型"""
        if model_id in self._models:
            del self._models[model_id]
            return self.save_config()
        return False
    
    def toggle_model(self, model_id: str) -> bool:
        """切换模型启用状态"""
        model = self._models.get(model_id)
        if model:
            model.enabled = not model.enabled
            return self.save_config()
        return False
    
    # ==================== 供应商管理 ====================
    
    def get_provider(self, provider_id: str) -> Optional[ProviderConfig]:
        """获取供应商配置"""
        return self._providers.get(provider_id)
    
    def get_all_providers(self) -> List[ProviderConfig]:
        """获取所有供应商"""
        return list(self._providers.values())
    
    def add_provider(self, provider: ProviderConfig) -> bool:
        """添加供应商"""
        self._providers[provider.id] = provider
        return self.save_config()
    
    def update_provider(self, provider_id: str, updates: Dict[str, Any]) -> bool:
        """更新供应商配置"""
        provider = self._providers.get(provider_id)
        if not provider:
            return False

        self._apply_updates(provider, updates)
        return self.save_config()
    
    def delete_provider(self, provider_id: str) -> bool:
        """删除供应商（仍有模型引用时拒绝，避免产生孤儿模型）"""
        if provider_id not in self._providers:
            return False

        referencing = [
            model.id for model in self._models.values()
            if model.provider == provider_id
        ]
        if referencing:
            logger.warning(
                f"供应商 {provider_id} 仍被模型引用，拒绝删除: {referencing}"
            )
            return False

        del self._providers[provider_id]
        return self.save_config()
    
    # ==================== Agent 配置 ====================
    
    def get_agent_config(self) -> AgentConfig:
        """获取 Agent 配置"""
        return self._agent_config

    def get_defaults(self) -> Dict[str, str]:
        """获取按用途声明的默认模型。"""
        return dict(self._defaults)

    def update_default(self, purpose: str, model_id: str) -> bool:
        """更新按用途默认模型并持久化。

        仅改动文件内的 defaults 区块，避免把内存中的其他配置（如 Agent
        角色）顺带写回文件，造成与本次切换无关的配置漂移。
        """
        if model_id not in self._models:
            return False
        try:
            data = load_model_config(self.config_path) if self.config_path.exists() else {}
        except Exception as e:
            logger.error(f"读取模型配置失败，无法更新默认模型: {e}")
            return False

        defaults = data.get("defaults")
        if not isinstance(defaults, dict):
            defaults = {}
        defaults[purpose] = model_id
        data["defaults"] = defaults
        data["last_updated"] = datetime.now().isoformat()

        try:
            save_model_config(self.config_path, data)
        except Exception as e:
            logger.error(f"保存默认模型失败: {e}")
            return False

        self._defaults[purpose] = model_id
        return True
    
    def update_agent_role(self, role: str, model_id: str) -> bool:
        """更新 Agent 角色模型"""
        if role not in ["architect", "frontend", "backend", "reviewer", "fallback"]:
            return False
        self._agent_config.roles[role] = model_id
        return self.save_config()
    
    def update_fallback_chain(self, chain: List[str]) -> bool:
        """更新降级链"""
        self._agent_config.fallback_chain = chain
        return self.save_config()
    
    # ==================== 工具方法 ====================
    
    def get_models_by_type(self, model_type: str) -> List[ModelConfig]:
        """按类型获取模型"""
        return [m for m in self._models.values() if m.model_type == model_type and m.enabled]
    
    def get_chat_models(self) -> List[ModelConfig]:
        """获取聊天模型"""
        return self.get_models_by_type("chat")
    
    def get_embedding_models(self) -> List[ModelConfig]:
        """获取嵌入模型"""
        return self.get_models_by_type("embedding")
    
    def get_vision_models(self) -> List[ModelConfig]:
        """获取视觉模型"""
        return self.get_models_by_type("vision") + self.get_models_by_type("image")
    
    def get_reasoning_models(self) -> List[ModelConfig]:
        """获取推理模型"""
        return [m for m in self._models.values() if m.is_reasoning and m.enabled]
    
    def get_model_by_name(self, name: str) -> Optional[ModelConfig]:
        """通过 API 名称获取模型"""
        for m in self._models.values():
            if m.name == name:
                return m
        return None
    
# 全局单例
import threading

_manager: Optional[ModelConfigManager] = None
_lock: threading.Lock = threading.Lock()


def get_model_config_manager() -> ModelConfigManager:
    """获取模型配置管理器单例"""
    global _manager
    if _manager is None:
        with _lock:
            if _manager is None:
                _manager = ModelConfigManager()
    return _manager


def reload_model_config():
    """重新加载配置"""
    global _manager
    with _lock:
        _manager = None
        _manager = ModelConfigManager()
        ModelConfigManager._refresh_runtime_config()
    return _manager
