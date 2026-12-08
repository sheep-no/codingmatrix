import { flushPromises, mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const getServices = vi.fn()
const startGuard = vi.fn()
const userStore = { token: 't', isSuperUser: false }

vi.mock('@/utils/api/index', () => ({
  createApiClient: () => ({})
}))

vi.mock('@/utils/api/admin', () => ({
  createAdminClient: () => ({
    getServices,
    startGuard
  })
}))

vi.mock('@/stores/user', () => ({
  useUserStore: () => userStore
}))

import ServiceManager from './ServiceManager.vue'

describe('ServiceManager', () => {
  beforeEach(() => {
    userStore.isSuperUser = false
    getServices.mockReset()
    getServices.mockResolvedValue({ services: [], learned: 0, enabled: 0 })
    startGuard.mockReset()
    startGuard.mockResolvedValue({ message: '已启动监控：api' })
  })

  it('renders the service board and empty list', async () => {
    const wrapper = mount(ServiceManager)
    expect(wrapper.get('h2').text()).toBe('服务管理')
    expect(wrapper.text()).toContain('启动服务监控')
    expect(wrapper.text()).toContain('服务列表')
    await flushPromises()
    expect(wrapper.text()).toContain('暂无服务')
    expect(wrapper.text()).toContain('已学习服务')
  })

  it('shows fullwidth colons on service details', async () => {
    getServices.mockResolvedValue({
      services: [
        {
          name: 'api',
          port: 8000,
          restart_cmd: 'systemctl restart api',
          process_signature: 'uvicorn',
          fuse_enabled: true
        }
      ],
      learned: 1,
      enabled: 1
    })
    const wrapper = mount(ServiceManager)
    await flushPromises()
    expect(wrapper.text()).toContain('端口：8000')
    expect(wrapper.text()).toContain('重启命令：')
    expect(wrapper.text()).toContain('进程签名：')
    expect(wrapper.text()).toContain('熔断状态：')
  })

  it('disables start monitoring for admins and allows superadmins', async () => {
    const adminWrapper = mount(ServiceManager)
    await flushPromises()
    const adminButton = adminWrapper.findAll('button').find(node => node.text() === '启动监控')
    expect(adminButton.element.disabled).toBe(true)
    expect(adminWrapper.text()).toContain('启动监控仅超级管理员可操作')
    adminWrapper.unmount()

    userStore.isSuperUser = true
    const superWrapper = mount(ServiceManager)
    await flushPromises()
    const superButton = superWrapper.findAll('button').find(node => node.text() === '启动监控')
    expect(superButton.element.disabled).toBe(false)
    superWrapper.unmount()
  })

  it('explains command risk and validates port and shell metacharacters', async () => {
    userStore.isSuperUser = true
    const wrapper = mount(ServiceManager)
    await flushPromises()

    expect(wrapper.text()).toContain('用途与风险')
    expect(wrapper.text()).toContain('systemctl restart nginx')
    expect(wrapper.text()).toContain('端口范围为 1-65535')
    expect(wrapper.get('#port').attributes('min')).toBe('1')
    expect(wrapper.get('#port').attributes('max')).toBe('65535')
    expect(wrapper.get('#restart-cmd').attributes('maxlength')).toBe('512')

    const startButton = wrapper.findAll('button').find(node => node.text() === '启动监控')
    await wrapper.get('#service-name').setValue('api')
    await wrapper.get('#port').setValue('70000')
    await wrapper.get('#restart-cmd').setValue('systemctl restart api')
    await startButton.trigger('click')
    await flushPromises()

    expect(startGuard).not.toHaveBeenCalled()
    expect(wrapper.text()).toContain('端口号必须是 1-65535 的整数')

    await wrapper.get('#port').setValue('8000')
    await wrapper.get('#restart-cmd').setValue('systemctl restart api; rm -rf /tmp/demo')
    await startButton.trigger('click')
    await flushPromises()

    expect(startGuard).not.toHaveBeenCalled()
    expect(wrapper.text()).toContain('重启命令不能包含：分号')

    await wrapper.get('#restart-cmd').setValue('  systemctl restart api  ')
    await startButton.trigger('click')
    await flushPromises()

    expect(startGuard).toHaveBeenCalledWith({
      service_name: 'api',
      port: 8000,
      restart_cmd: 'systemctl restart api'
    })
    wrapper.unmount()
  })

  it('opens fuse dialog with dialog semantics and closes on Escape', async () => {
    getServices.mockResolvedValue({
      services: [{ name: 'api', port: 8000, restart_cmd: 'restart', process_signature: 'uvicorn' }],
      learned: 1,
      enabled: 1
    })
    const wrapper = mount(ServiceManager, { attachTo: document.body })
    await flushPromises()

    await wrapper.get('button[title="熔断配置"]').trigger('click')

    const dialog = wrapper.get('[role="dialog"]')
    expect(dialog.attributes('aria-modal')).toBe('true')
    expect(dialog.attributes('aria-labelledby')).toBe('fuse-modal-title')
    expect(wrapper.get('#fuse-modal-title').exists()).toBe(true)

    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }))
    await flushPromises()

    expect(wrapper.find('[role="dialog"]').exists()).toBe(false)
    wrapper.unmount()
  })
})
