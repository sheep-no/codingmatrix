import { flushPromises, mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const providerStore = vi.hoisted(() => ({
  addProvider: vi.fn(),
  syncModels: vi.fn(),
  testProvider: vi.fn(),
  listProviders: vi.fn(),
  loadFromStorage: vi.fn(),
  providers: []
}))

const apiKeyStore = vi.hoisted(() => ({
  fetchPublicKey: vi.fn()
}))

const messages = vi.hoisted(() => ({
  success: vi.fn(),
  warning: vi.fn(),
  error: vi.fn()
}))

vi.mock('@/stores/providers', () => ({ useProviderStore: () => providerStore }))
vi.mock('@/stores/apikey', () => ({ useApiKeyStore: () => apiKeyStore }))
vi.mock('@/utils/crypto', () => ({
  encryptWithRSAPublicKey: vi.fn().mockResolvedValue('encrypted-key')
}))
vi.mock('element-plus', () => ({
  ElMessage: messages,
  ElMessageBox: { confirm: vi.fn() }
}))

import DynamicProviderManager from './DynamicProviderManager.vue'

async function fillAndSubmit(wrapper) {
  await wrapper.find('#provider-name').setValue('自建网关')
  await wrapper.find('#provider-base_url').setValue('https://api.example.com/v1')
  await wrapper.find('#provider-api_key').setValue('sk-test-123456')
  await wrapper.find('.submit-btn').trigger('click')
  await flushPromises()
}

describe('自定义供应商添加后同步模型', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    providerStore.providers = []
    providerStore.listProviders.mockResolvedValue([])
    apiKeyStore.fetchPublicKey.mockResolvedValue('public-key-pem')
  })

  it('供应商名称占位符使用中性示例', async () => {
    const wrapper = mount(DynamicProviderManager)
    await flushPromises()

    expect(wrapper.get('#provider-name').attributes('placeholder')).toBe('例如：公司内网网关')
  })

  it('添加成功后自动同步模型并提示结果', async () => {
    providerStore.addProvider.mockResolvedValue({ id: 'p-1' })
    providerStore.syncModels.mockResolvedValue({ count: 5, error: '' })

    const wrapper = mount(DynamicProviderManager)
    await flushPromises()
    await fillAndSubmit(wrapper)

    expect(providerStore.syncModels).toHaveBeenCalledWith('p-1', true)
    expect(messages.success).toHaveBeenCalledWith(
      '供应商 "自建网关" 已添加，同步到 5 个模型'
    )
  })

  it('同步失败时提示保留供应商并可稍后重试', async () => {
    providerStore.addProvider.mockResolvedValue({ id: 'p-2' })
    providerStore.syncModels.mockResolvedValue({ count: 0, error: '401 Unauthorized' })

    const wrapper = mount(DynamicProviderManager)
    await flushPromises()
    await fillAndSubmit(wrapper)

    expect(messages.warning).toHaveBeenCalledWith(
      '供应商 "自建网关" 已添加，但模型同步失败：401 Unauthorized。可稍后点击「同步模型」重试'
    )
  })

  it('Anthropic 供应商在同步模型后再做连接测试', async () => {
    providerStore.addProvider.mockResolvedValue({ id: 'p-3' })
    providerStore.syncModels.mockResolvedValue({ count: 7, error: '' })
    providerStore.testProvider = vi.fn().mockResolvedValue({ success: true, message: 'ok' })

    const wrapper = mount(DynamicProviderManager)
    await flushPromises()
    await wrapper.find('#provider-name').setValue('Claude 代理')
    await wrapper.find('#provider-base_url').setValue('https://api.example.com/v1')
    await wrapper.find('#provider-protocol').setValue('anthropic')
    await wrapper.find('#provider-api_key').setValue('sk-ant-123456')
    await wrapper.find('.submit-btn').trigger('click')
    await flushPromises()

    expect(providerStore.testProvider).toHaveBeenCalledWith('p-3')
    expect(messages.success).toHaveBeenCalledWith(
      '供应商 "Claude 代理" 已添加，同步到 7 个模型'
    )
  })

  it('Anthropic 连接测试失败时提示同步失败', async () => {
    providerStore.addProvider.mockResolvedValue({ id: 'p-4' })
    providerStore.syncModels.mockResolvedValue({ count: 7, error: '' })
    providerStore.testProvider = vi.fn().mockResolvedValue({ success: false, message: '401 Unauthorized' })

    const wrapper = mount(DynamicProviderManager)
    await flushPromises()
    await wrapper.find('#provider-name').setValue('Claude 代理')
    await wrapper.find('#provider-base_url').setValue('https://api.example.com/v1')
    await wrapper.find('#provider-protocol').setValue('anthropic')
    await wrapper.find('#provider-api_key').setValue('sk-ant-123456')
    await wrapper.find('.submit-btn').trigger('click')
    await flushPromises()

    expect(messages.warning).toHaveBeenCalledWith(
      '供应商 "Claude 代理" 已添加，但模型同步失败：401 Unauthorized。可稍后点击「同步模型」重试'
    )
  })

  it('接口地址不是 http/https 时就地提示并禁用提交', async () => {
    providerStore.addProvider.mockResolvedValue({ id: 'p-invalid' })

    const wrapper = mount(DynamicProviderManager)
    await flushPromises()
    await wrapper.find('#provider-name').setValue('自建网关')
    await wrapper.find('#provider-api_key').setValue('sk-test-123456')

    await wrapper.find('#provider-base_url').setValue('not-a-url')
    expect(wrapper.find('#provider-base_url-error').text()).toBe(
      '请输入完整的 http/https 接口地址，例如 https://api.example.com/v1'
    )
    expect(wrapper.find('.submit-btn').element.disabled).toBe(true)

    await wrapper.find('#provider-base_url').setValue('ftp://api.example.com/v1')
    expect(wrapper.find('#provider-base_url-error').text()).toBe('接口地址必须使用 http 或 https 协议')
    expect(wrapper.find('.submit-btn').element.disabled).toBe(true)
    expect(providerStore.addProvider).not.toHaveBeenCalled()

    await wrapper.find('#provider-base_url').setValue('https://api.example.com/v1')
    expect(wrapper.find('#provider-base_url-error').exists()).toBe(false)
    expect(wrapper.find('.submit-btn').element.disabled).toBe(false)
  })

  it('供应商名称重复时就地提示并阻止提交', async () => {
    providerStore.providers = [{ id: 'p-1', name: 'qa-dup' }]

    const wrapper = mount(DynamicProviderManager)
    await flushPromises()
    await wrapper.find('#provider-name').setValue(' qa-dup ')
    await wrapper.find('#provider-base_url').setValue('https://api.example.com/v1')
    await wrapper.find('#provider-api_key').setValue('sk-test-123456')

    expect(wrapper.find('#provider-name-error').text()).toBe('名称已存在，请换一个名称')
    expect(wrapper.find('.submit-btn').element.disabled).toBe(true)
    expect(providerStore.addProvider).not.toHaveBeenCalled()
  })

  it('删除确认框使用中文按钮文案', async () => {
    providerStore.providers = [{ id: 'p-5', name: '待删除供应商' }]
    providerStore.deleteProvider = vi.fn().mockResolvedValue(undefined)

    const wrapper = mount(DynamicProviderManager)
    await flushPromises()
    await wrapper.find('.delete-btn').trigger('click')
    await flushPromises()

    const { ElMessageBox } = await import('element-plus')
    expect(ElMessageBox.confirm).toHaveBeenCalledWith(
      '确定要删除供应商 "待删除供应商" 吗？',
      '确认删除',
      expect.objectContaining({
        confirmButtonText: '确定',
        cancelButtonText: '取消',
      })
    )
    expect(providerStore.deleteProvider).toHaveBeenCalledWith('p-5')
  })
})
