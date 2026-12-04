import { flushPromises, mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const apiMock = vi.hoisted(() => ({
  get: vi.fn(),
  post: vi.fn(),
  put: vi.fn(),
  delete: vi.fn(),
}))

const messages = vi.hoisted(() => ({
  success: vi.fn(),
  warning: vi.fn(),
  error: vi.fn(),
}))

const confirmMock = vi.hoisted(() => vi.fn())

vi.mock('@/utils/api/index', () => ({ api: apiMock }))
vi.mock('element-plus', () => ({
  ElMessage: messages,
  ElMessageBox: { confirm: confirmMock },
}))

import AdminModelManager from './AdminModelManager.vue'

function jsonResponse(data, ok = true) {
  return {
    ok,
    status: ok ? 200 : 500,
    statusText: ok ? 'OK' : 'Server Error',
    json: vi.fn().mockResolvedValue(data),
  }
}

const MODELS = [
  {
    id: 'qwen3-8b',
    name: 'Qwen3 8B',
    model_key: 'Qwen/Qwen3-8B',
    description: '通用模型',
    model_type: 'chat',
    capabilities: ['text'],
    tags: ['通用'],
    is_default: true,
  },
  {
    id: 'qwen2.5-7b',
    name: 'Qwen2.5 7B',
    model_key: 'Qwen/Qwen2.5-7B-Instruct',
    description: '轻量模型',
    model_type: 'chat',
    capabilities: ['text'],
    tags: ['快速'],
    is_default: false,
  },
  {
    id: 'bge-m3',
    name: 'BGE M3',
    model_key: 'BAAI/bge-m3',
    description: '多语言嵌入模型',
    model_type: 'embedding',
    capabilities: ['text'],
    tags: ['嵌入'],
    is_default: false,
  },
]

function mockApi() {
  apiMock.get.mockImplementation((url) => {
    if (url === '/api/v1/models/') {
      return Promise.resolve(jsonResponse({ models: MODELS }))
    }
    if (url === '/api/v2/models/context-lengths') {
      return Promise.resolve(jsonResponse({ success: true, models: {} }))
    }
    if (url === '/api/v1/health/models') {
      return Promise.resolve(
        jsonResponse({
          models: {
            'Qwen/Qwen3-8B': {
              health_score: 84.37,
              success_rate: 1,
              avg_latency_ms: 5210.5,
              p95_latency_ms: 6210.5,
              p95_is_estimated: true,
              total_requests: 6,
              sample_size: 3,
              status: 'healthy',
            },
          },
        })
      )
    }
    return Promise.resolve(jsonResponse({}))
  })
}

describe('系统模型管理', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    mockApi()
    confirmMock.mockResolvedValue('confirm')
  })

  it('renders a visible set-default action for non-default models', async () => {
    const wrapper = mount(AdminModelManager)
    await flushPromises()

    const buttons = wrapper.findAll('.set-default-btn')
    expect(buttons).toHaveLength(1)
    expect(buttons[0].text()).toBe('设为默认')
    wrapper.unmount()
  })

  it('switches the default model through the admin endpoint', async () => {
    apiMock.post.mockResolvedValue(
      jsonResponse({ success: true, new_default: 'qwen2.5-7b' })
    )
    const wrapper = mount(AdminModelManager)
    await flushPromises()

    await wrapper.find('.set-default-btn').trigger('click')
    await flushPromises()

    expect(confirmMock).toHaveBeenCalled()
    expect(apiMock.post).toHaveBeenCalledWith('/api/v2/models/default', {
      model_id: 'qwen2.5-7b',
    })
    expect(messages.success).toHaveBeenCalledWith('默认模型已切换为 qwen2.5-7b')
    wrapper.unmount()
  })

  it('explains health thresholds and marks estimated P95 samples', async () => {
    const wrapper = mount(AdminModelManager)
    await flushPromises()

    const legend = wrapper.find('.health-legend').text()
    expect(legend).toContain('健康分 ≥80')
    expect(legend).toContain('样本少于 5 次时 P95 以平均延迟估算')
    expect(legend).toContain('调用次数为 0 表示该模型尚未产生实际调用')

    const hint = wrapper.find('.metric-hint')
    expect(hint.exists()).toBe(true)
    expect(hint.text()).toBe('估算')
    wrapper.unmount()
  })

  it('shows unknown instead of a health score when a model has no samples', async () => {
    const wrapper = mount(AdminModelManager)
    await flushPromises()

    const cards = wrapper.findAll('.health-card')
    const unknown = cards.find((card) => card.text().includes('Qwen2.5 7B'))
    expect(unknown.classes()).toContain('unknown')
    expect(unknown.text()).toContain('未知')
    expect(unknown.text()).toContain('0')
    wrapper.unmount()
  })

  it('hides the set-default action for non-chat models', async () => {
    const wrapper = mount(AdminModelManager)
    await flushPromises()

    const embedding = wrapper
      .findAll('.model-card')
      .find((card) => card.text().includes('BGE M3'))
    expect(embedding.exists()).toBe(true)
    expect(embedding.find('.set-default-btn').exists()).toBe(false)
    wrapper.unmount()
  })

  it('blocks switching to a non-chat model from the card body', async () => {
    const wrapper = mount(AdminModelManager)
    await flushPromises()

    const embedding = wrapper
      .findAll('.model-card')
      .find((card) => card.text().includes('BGE M3'))
    await embedding.trigger('click')
    await flushPromises()

    expect(messages.warning).toHaveBeenCalledWith('只有对话模型可以设为聊天默认模型')
    expect(confirmMock).not.toHaveBeenCalled()
    wrapper.unmount()
  })
})
