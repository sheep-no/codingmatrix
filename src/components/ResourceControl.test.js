import { flushPromises, mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const mocks = vi.hoisted(() => ({
  isSuperUser: false,
  getAdminConfig: vi.fn(),
  getLogConfig: vi.fn(),
  getRateLimitStats: vi.fn(),
  getSystemStatus: vi.fn(),
  getWebSocketStats: vi.fn(),
  getMemoryStats: vi.fn(),
  getServices: vi.fn(),
  batchUpdateAdminConfig: vi.fn(),
  updateAdminConfigByKey: vi.fn(),
  updateGlobalLogLevel: vi.fn(),
  updateGlobalRateLimit: vi.fn(),
  updateIpRateLimit: vi.fn(),
  updateUserRateLimit: vi.fn(),
  toggleRateLimit: vi.fn()
}))

vi.mock('@/stores/user', () => ({
  useUserStore: () => ({
    get isSuperUser() {
      return mocks.isSuperUser
    }
  })
}))

vi.mock('../utils/api/index', () => ({ api: {} }))

vi.mock('../utils/api/admin', () => ({
  createAdminClient: () => ({
    getAdminConfig: mocks.getAdminConfig,
    getLogConfig: mocks.getLogConfig,
    getRateLimitStats: mocks.getRateLimitStats,
    getSystemStatus: mocks.getSystemStatus,
    getWebSocketStats: mocks.getWebSocketStats,
    getMemoryStats: mocks.getMemoryStats,
    getServices: mocks.getServices,
    batchUpdateAdminConfig: mocks.batchUpdateAdminConfig,
    updateAdminConfigByKey: mocks.updateAdminConfigByKey,
    updateGlobalLogLevel: mocks.updateGlobalLogLevel,
    updateGlobalRateLimit: mocks.updateGlobalRateLimit,
    updateIpRateLimit: mocks.updateIpRateLimit,
    updateUserRateLimit: mocks.updateUserRateLimit,
    toggleRateLimit: mocks.toggleRateLimit
  })
}))

import ResourceControl from './ResourceControl.vue'

const mountResourceControl = async () => {
  const wrapper = mount(ResourceControl)
  await flushPromises()
  return wrapper
}

describe('ResourceControl 权限分层', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    mocks.isSuperUser = false
    mocks.getAdminConfig.mockResolvedValue({
      configs: {
        docker_max_memory: '512m',
        docker_initial_memory: '256m',
        docker_image: 'alpha',
        docker_max_containers: 5,
        db_pool_size: 5,
        db_max_overflow: 10,
        db_pool_timeout: 10,
        log_retention_days: 7
      },
      feature_status: {
        docker: true,
        aicloud: true,
        project: true,
        workflow: true
      }
    })
    mocks.getLogConfig.mockResolvedValue({ log_level: 'WARNING', log_to_file: true })
    mocks.getRateLimitStats.mockResolvedValue({
      enabled: true,
      global_limit: [1000, 60],
      ip_limit: [100, 60],
      user_limit: [50, 60],
      current_stats: null
    })
    mocks.getSystemStatus.mockResolvedValue({
      cpu_percent: 1,
      memory: { percent: 10, used: 1, total: 10 },
      disk: { percent: 10, used: 1, total: 10 },
      docker: { running: 0, max_allowed: 5 }
    })
    mocks.getWebSocketStats.mockResolvedValue({ current: 0, max: 50 })
    mocks.getMemoryStats.mockResolvedValue({
      process: { rss_mb: 1, percent: 1 },
      system: { percent: 10, available_mb: 100 },
      recommendations: { suggestions: [] }
    })
    mocks.getServices.mockResolvedValue({ services: [] })
  })

  it('管理员下配置整组只读，且即时更新入口不发起写请求', async () => {
    const wrapper = await mountResourceControl()

    expect(wrapper.get('.permission-banner').text()).toContain('配置项为只读')
    const controls = wrapper.findAll('.config-content input, .config-content select')
    expect(controls.length).toBeGreaterThan(0)
    expect(controls.every(control => control.attributes('disabled') !== undefined)).toBe(true)

    expect(wrapper.get('.save-btn').attributes('disabled')).toBeDefined()
    expect(wrapper.get('.backup-btn.primary').attributes('disabled')).toBeDefined()
    expect(wrapper.get('.backup-actions .backup-btn:not(.primary)').attributes('disabled')).toBeDefined()

    for (const button of wrapper.findAll('.preset-btn, .config-btn')) {
      await button.trigger('click')
    }
    const featureSwitch = wrapper.get('.feature-item input[type="checkbox"]')
    featureSwitch.element.checked = false
    await featureSwitch.trigger('change')
    await flushPromises()

    expect(mocks.updateGlobalLogLevel).not.toHaveBeenCalled()
    expect(mocks.updateAdminConfigByKey).not.toHaveBeenCalled()
    expect(mocks.updateGlobalRateLimit).not.toHaveBeenCalled()
    expect(mocks.updateIpRateLimit).not.toHaveBeenCalled()
    expect(mocks.updateUserRateLimit).not.toHaveBeenCalled()
    expect(mocks.toggleRateLimit).not.toHaveBeenCalled()
    expect(mocks.batchUpdateAdminConfig).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('超级管理员可正常编辑配置', async () => {
    mocks.isSuperUser = true
    const wrapper = await mountResourceControl()

    expect(wrapper.find('.permission-banner').exists()).toBe(false)
    const controls = wrapper.findAll('.config-content input, .config-content select')
    expect(controls.every(control => control.attributes('disabled') === undefined)).toBe(true)
    expect(wrapper.get('.save-btn').attributes('disabled')).toBeUndefined()
    expect(wrapper.get('.preset-btn').attributes('disabled')).toBeUndefined()
    wrapper.unmount()
  })
})
