import { createPinia, setActivePinia } from 'pinia'
import { flushPromises, shallowMount } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

vi.mock('@/utils/api/index', () => ({
  api: { getRequirementAssociations: vi.fn(), get: vi.fn() }
}))

import Bottominput from './bottominput.vue'
import { api } from '@/utils/api/index'

function mountInput() {
  return shallowMount(Bottominput, {
    global: {
      plugins: [createPinia()],
      stubs: {
        FileDropZone: { template: '<div />', methods: { setupDropZone() {}, cleanupDropZone() {} } }
      }
    }
  })
}

describe('bottominput 需求联想面板', () => {
  beforeEach(() => {
    setActivePinia(createPinia())
    vi.useFakeTimers()
    api.getRequirementAssociations.mockReset()
    api.get.mockReset()
    api.get.mockResolvedValue({ ok: false })
  })

  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it('按后端字段 category/content 渲染，点击后追加文本并只移除该项', async () => {
    api.getRequirementAssociations.mockResolvedValue({
      items: [
        { content: '建议A', category: 'functional', confidence: 0.9 },
        { content: '建议B', category: 'risk', confidence: 0.8 }
      ]
    })

    const wrapper = mountInput()
    const state = wrapper.vm.$.setupState
    state.inputMessage = 'x'.repeat(25)

    await vi.advanceTimersByTimeAsync(800)
    await flushPromises()

    const rows = wrapper.findAll('.association-item')
    expect(rows).toHaveLength(2)
    expect(rows[0].text()).toContain('functional')
    expect(rows[0].text()).toContain('建议A')
    expect(rows[1].text()).toContain('risk')
    expect(rows[1].text()).toContain('建议B')

    await rows[0].trigger('click')
    await vi.advanceTimersByTimeAsync(300)
    await flushPromises()

    expect(state.inputMessage).toContain('建议A')
    const remaining = wrapper.findAll('.association-item')
    expect(remaining).toHaveLength(1)
    expect(remaining[0].text()).toContain('建议B')

    wrapper.unmount()
  })
})

describe('bottominput 编辑态隔离', () => {
  beforeEach(() => {
    setActivePinia(createPinia())
  })

  it('不声明 editMessage 编辑态，composer 只承载新消息', async () => {
    const wrapper = mountInput()
    await flushPromises()

    const textarea = wrapper.get('textarea.chat-input')
    expect(textarea.element.value).toBe('')
    expect(textarea.classes()).not.toContain('edit-mode')
    expect(wrapper.find('.cancel-edit-btn').exists()).toBe(false)
    expect(Object.keys(wrapper.vm.$props || {})).not.toContain('editMessage')

    wrapper.unmount()
  })
})

describe('bottominput 发送前校验', () => {
  beforeEach(() => {
    setActivePinia(createPinia())
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  it('校验不通过时保留草稿与附件，不触发 send', async () => {
    const wrapper = mountInput()
    const state = wrapper.vm.$.setupState
    state.userStore.isLoggedIn = true
    state.inputMessage = '保留这条草稿'
    state.attachedFiles = [{ id: 1, name: 'a.pdf', uploading: false }]
    const validateSend = vi.fn().mockResolvedValue(false)
    await wrapper.setProps({ validateSend })

    await state.sendMessage()

    expect(validateSend).toHaveBeenCalledTimes(1)
    expect(wrapper.emitted('send')).toBeUndefined()
    expect(state.inputMessage).toBe('保留这条草稿')
    expect(state.attachedFiles).toHaveLength(1)

    wrapper.unmount()
  })

  it('校验通过后携带 fileId 发送并清空草稿', async () => {
    const wrapper = mountInput()
    const state = wrapper.vm.$.setupState
    state.userStore.isLoggedIn = true
    state.inputMessage = '发送这条'
    state.attachedFiles = [{ serverId: 7, fileId: 7, name: 'a.pdf', uploading: false }]
    const validateSend = vi.fn().mockResolvedValue(true)
    await wrapper.setProps({ validateSend })

    await state.sendMessage()

    const payload = wrapper.emitted('send')?.[0]?.[0]
    expect(payload.files[0].fileId).toBe(7)
    expect(state.inputMessage).toBe('')
    expect(state.attachedFiles).toHaveLength(0)

    wrapper.unmount()
  })

  it('存在上传失败的附件时拦截发送并保留草稿与附件', async () => {
    const wrapper = mountInput()
    const state = wrapper.vm.$.setupState
    state.userStore.isLoggedIn = true
    state.inputMessage = '带失败附件'
    state.attachedFiles = [{ id: 2, name: 'broken.pdf', uploading: false, uploadError: true }]
    const validateSend = vi.fn().mockResolvedValue(true)
    await wrapper.setProps({ validateSend })

    await state.sendMessage()

    expect(validateSend).not.toHaveBeenCalled()
    expect(wrapper.emitted('send')).toBeUndefined()
    expect(state.inputMessage).toBe('带失败附件')
    expect(state.attachedFiles).toHaveLength(1)

    wrapper.unmount()
  })
})

describe('bottominput 模型选择', () => {
  beforeEach(() => {
    setActivePinia(createPinia())
    api.getRequirementAssociations.mockReset()
    api.get.mockReset()
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  it('加载模型列表时过滤掉嵌入、语音、视觉等非对话模型', async () => {
    api.get.mockResolvedValue({
      ok: true,
      json: async () => ({
        models: [
          { id: 'qwen3-8b', name: 'Qwen3 8B', tags: ['通用', '架构'] },
          { id: 'deepseek-r1', name: 'DeepSeek R1', tags: ['推理', '代码'] },
          { id: 'bge-m3', name: 'BGE M3', tags: ['嵌入', '检索'] },
          { id: 'sense-voice', name: 'SenseVoice', tags: ['语音', 'ASR'] }
        ]
      })
    })

    const wrapper = mountInput()
    await flushPromises()

    const ids = wrapper.vm.$.setupState.availableModels.map(m => m.id)
    expect(ids).toEqual(['qwen3-8b', 'deepseek-r1'])

    wrapper.unmount()
  })

  it('选择模型后在发送负载中携带 model，未选择时为 undefined', async () => {
    api.get.mockResolvedValue({
      ok: true,
      json: async () => ({ models: [{ id: 'qwen3-8b', name: 'Qwen3 8B', tags: [] }] })
    })

    const wrapper = mountInput()
    await flushPromises()
    const state = wrapper.vm.$.setupState
    state.userStore.isLoggedIn = true
    state.inputMessage = '你好'

    await state.sendMessage()
    expect(wrapper.emitted('send')?.[0]?.[0].model).toBeUndefined()

    state.inputMessage = '你好'
    state.selectedModel = 'qwen3-8b'
    await state.sendMessage()
    expect(wrapper.emitted('send')?.[1]?.[0].model).toBe('qwen3-8b')

    wrapper.unmount()
  })
})
