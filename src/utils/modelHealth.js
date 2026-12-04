export function buildModelsWithHealth(models, healthData) {
  const health = healthData || {}
  // /health/models 以运行时模型名（model_key）为键，模型列表里的 id 是
  // 配置主键，二者不同，必须按 model_key / name 匹配。
  const lookup = (model) => health[model.model_key] || health[model.name] || null
  return (models || []).map(model => {
    const metrics = lookup(model)
    return {
      ...model,
      health_score: metrics?.health_score,
      success_rate: metrics?.success_rate,
      avg_latency: metrics?.avg_latency_ms,
      p95_latency: metrics?.p95_latency_ms,
      p95_is_estimated: metrics?.p95_is_estimated,
      total_calls: metrics?.total_requests,
      sample_size: metrics?.sample_size,
      health_status: metrics?.status,
    }
  })
}
