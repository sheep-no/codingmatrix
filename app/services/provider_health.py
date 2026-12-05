"""
供应商健康检查

测试 API Key 是否有效：
- 使用简单的模型推理测试
- 5 秒超时
- 返回成功/失败及错误信息
"""
import logging
from typing import Optional, Tuple

import httpx

logger = logging.getLogger(__name__)

# 测试超时时间（秒）
TEST_TIMEOUT = 5

# 测试提示
TEST_PROMPT = "1+1=?"
TEST_EXPECTED = "2"

# 各供应商配置
#
# model 选用各供应商的免费额度模型，避免用付费模型探测导致免费 Key 被误判为无效：
# - 硅基流动 Qwen/Qwen2.5-7B-Instruct 为免费模型（DisplayName 标注 Free）
# - 智谱 glm-4-flash-250414 为官方免费文本模型；裸名 glm-4-flash 已不在当前模型清单中
PROVIDER_CONFIGS = {
    "siliconflow": {
        "base_url": "https://api.siliconflow.cn/v1",
        "model": "Qwen/Qwen2.5-7B-Instruct",
    },
    "openai": {
        "base_url": "https://api.openai.com/v1",
        "model": "gpt-3.5-turbo",
    },
    "anthropic": {
        "base_url": "https://api.anthropic.com",
        "model": "claude-3-haiku-20240307",
    },
    "bailian": {
        "base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
        "model": "qwen-turbo",
    },
    "glm": {
        "base_url": "https://open.bigmodel.cn/api/paas/v4",
        "model": "glm-4-flash-250414",
    },
    "deepseek": {
        "base_url": "https://api.deepseek.com/v1",
        "model": "deepseek-chat",
    },
}


class ProviderHealthChecker:
    """供应商健康检查器"""

    async def fetch_models(self, provider: str, api_key: str) -> list[str]:
        """尽力获取供应商可用模型列表；失败时返回空列表，不影响连通性结论。"""
        config = PROVIDER_CONFIGS.get(provider)
        if config is None:
            return []

        url = f"{config['base_url']}/models"
        if provider == "anthropic":
            headers = {
                "x-api-key": api_key,
                "anthropic-version": "2023-06-01",
            }
        else:
            headers = {"Authorization": f"Bearer {api_key}"}

        try:
            async with httpx.AsyncClient(timeout=TEST_TIMEOUT) as client:
                response = await client.get(url, headers=headers)
            if response.status_code != 200:
                return []
            payload = response.json()
            items = payload.get("data", []) if isinstance(payload, dict) else []
            if not isinstance(items, list):
                return []
            models = []
            for item in items:
                if isinstance(item, dict):
                    model_id = item.get("id") or item.get("name")
                    if model_id:
                        models.append(str(model_id))
                elif isinstance(item, str):
                    models.append(item)
            return list(dict.fromkeys(models))
        except Exception as exc:
            logger.info("获取供应商模型列表失败 | provider=%s | error=%s", provider, exc)
            return []
    
    async def check(self, provider: str, api_key: str) -> Tuple[bool, str]:
        """
        检查供应商 API Key 是否有效
        
        Args:
            provider: 供应商名称
            api_key: API Key
            
        Returns:
            (success, message)
        """
        success, message, _ = await self.check_detailed(provider, api_key)
        return success, message

    async def check_detailed(
        self, provider: str, api_key: str
    ) -> Tuple[bool, str, bool]:
        """检查供应商 API Key，并区分失败是否可归因于 Key 本身。

        Returns:
            (success, message, definitive)。``definitive`` 为 True 表示结论由
            服务端明确给出（如 401/403/不支持的供应商），可据此停用该 Key；
            为 False 表示超时、连接失败、限流等瞬时或服务端侧问题，调用方
            不应据此改变 Key 的可用状态。
        """
        config = PROVIDER_CONFIGS.get(provider)
        if config is None:
            return False, f"不支持的供应商：{provider}", True

        checker = getattr(self, f"_check_{provider}", None)
        if checker is not None:
            return await checker(api_key, config)

        # 默认使用 OpenAI 兼容接口检查
        return await self._check_openai_compatible(api_key, config)

    async def _check_siliconflow(self, api_key: str, config: dict) -> Tuple[bool, str]:
        """检查硅基流动"""
        return await self._check_openai_compatible(api_key, config)

    async def _check_openai(self, api_key: str, config: dict) -> Tuple[bool, str]:
        """检查 OpenAI"""
        return await self._check_openai_compatible(api_key, config)

    async def _check_bailian(self, api_key: str, config: dict) -> Tuple[bool, str]:
        """检查阿里百炼"""
        return await self._check_openai_compatible(api_key, config)

    async def _check_glm(self, api_key: str, config: dict) -> Tuple[bool, str]:
        """检查智谱 GLM"""
        return await self._check_openai_compatible(api_key, config)

    async def _check_deepseek(self, api_key: str, config: dict) -> Tuple[bool, str]:
        """检查 DeepSeek"""
        return await self._check_openai_compatible(api_key, config)
    
    async def _check_anthropic(self, api_key: str, config: dict) -> Tuple[bool, str, bool]:
        """检查 Anthropic"""
        url = f"{config['base_url']}/v1/messages"
        headers = {
            "x-api-key": api_key,
            "anthropic-version": "2023-06-01",
            "content-type": "application/json",
        }
        payload = {
            "model": config["model"],
            "max_tokens": 10,
            "messages": [
                {"role": "user", "content": TEST_PROMPT}
            ],
        }
        
        try:
            async with httpx.AsyncClient(timeout=TEST_TIMEOUT) as client:
                response = await client.post(url, headers=headers, json=payload)
                
                if response.status_code == 200:
                    return True, "连接成功", True
                elif response.status_code == 401:
                    return False, "API Key 无效", True
                elif response.status_code == 403:
                    return False, "权限不足", True
                else:
                    # 5xx、429 等由服务端或限流引起，不能据此判定 Key 无效
                    return False, f"HTTP {response.status_code}: {response.text[:100]}", False
        except httpx.TimeoutException:
            return False, "请求超时", False
        except Exception as e:
            return False, f"连接失败：{str(e)}", False

    async def _check_openai_compatible(self, api_key: str, config: dict) -> Tuple[bool, str, bool]:
        """检查 OpenAI 兼容接口"""
        url = f"{config['base_url']}/chat/completions"
        headers = {
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
        }
        payload = {
            "model": config["model"],
            "messages": [
                {"role": "user", "content": TEST_PROMPT}
            ],
            "max_tokens": 10,
        }
        
        try:
            async with httpx.AsyncClient(timeout=TEST_TIMEOUT) as client:
                response = await client.post(url, headers=headers, json=payload)
                
                if response.status_code == 200:
                    return True, "连接成功", True
                elif response.status_code == 401:
                    return False, "API Key 无效", True
                elif response.status_code == 403:
                    return False, "权限不足", True
                elif response.status_code == 429:
                    return False, "请求频率过高", False
                else:
                    return False, f"HTTP {response.status_code}: {response.text[:100]}", False
        except httpx.TimeoutException:
            return False, "请求超时", False
        except Exception as e:
            return False, f"连接失败：{str(e)}", False


# 全局单例
_health_checker: Optional[ProviderHealthChecker] = None


def get_health_checker() -> ProviderHealthChecker:
    """获取全局 ProviderHealthChecker 实例"""
    global _health_checker
    if _health_checker is None:
        _health_checker = ProviderHealthChecker()
    return _health_checker
