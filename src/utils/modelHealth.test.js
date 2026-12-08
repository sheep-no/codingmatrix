import { describe, expect, it } from 'vitest'
import { buildModelsWithHealth } from './modelHealth'

describe('buildModelsWithHealth', () => {
  const models = [
    { id: 1, name: 'Qwen3 8B', model_key: 'Qwen/Qwen3-8B' },
    { id: 2, name: 'DeepSeek R1', model_key: 'deepseek-ai/DeepSeek-R1-0528-Qwen3-8B' },
  ]

  it('matches health metrics by model_key instead of the numeric id', () => {
    const result = buildModelsWithHealth(models, {
      'Qwen/Qwen3-8B': {
        health_score: 84.37,
        success_rate: 1,
        avg_latency_ms: 5210.54,
        p95_latency_ms: 6120.1,
        p95_is_estimated: true,
        total_requests: 6,
        sample_size: 3,
        status: 'healthy',
      },
    })

    expect(result[0].health_score).toBe(84.37)
    expect(result[0].success_rate).toBe(1)
    expect(result[0].avg_latency).toBe(5210.54)
    expect(result[0].p95_latency).toBe(6120.1)
    expect(result[0].p95_is_estimated).toBe(true)
    expect(result[0].total_calls).toBe(6)
    expect(result[0].sample_size).toBe(3)
    expect(result[0].health_status).toBe('healthy')
  })

  it('falls back to the model name key', () => {
    const result = buildModelsWithHealth(models, {
      'DeepSeek R1': { health_score: 40, avg_latency_ms: 10, total_requests: 1 },
    })

    expect(result[1].health_score).toBe(40)
  })

  it('leaves unknown models without a health score so the UI shows 未知', () => {
    const result = buildModelsWithHealth(models, {})

    expect(result.every(model => model.health_score === undefined)).toBe(true)
  })
})
