import { mount } from '@vue/test-utils'
import { describe, expect, it, vi } from 'vitest'
import { ElMessage } from 'element-plus'

import NginxConfig from './NginxConfig.vue'

function stateValue(state, key) {
  const value = state[key]
  return value && typeof value === 'object' && 'value' in value ? value.value : value
}

function setStateValue(state, key, nextValue) {
  const value = state[key]
  if (value && typeof value === 'object' && 'value' in value) {
    value.value = nextValue
  } else {
    state[key] = nextValue
  }
}

async function importFile(wrapper, file) {
  wrapper.vm.$.setupState.handleFileImport({ target: { files: [file], value: '' } })
  await vi.waitFor(() => {
    expect(wrapper.get('.validation-message').exists()).toBe(true)
  })
}

describe('NginxConfig project import', () => {
  it('exposes a JSON-only import target distinct from the global file uploader', () => {
    const wrapper = mount(NginxConfig, { props: { visible: true } })

    expect(
      wrapper.get('[data-testid="nginx-config-import-input"]').attributes('accept')
    ).toBe('.json,application/json')
    wrapper.unmount()
  })

  it('restores a project exported by the same tool', async () => {
    const wrapper = mount(NginxConfig, { props: { visible: true } })
    const state = wrapper.vm.$.setupState
    const formData = stateValue(state, 'formData')

    setStateValue(state, 'nginxInstallPath', '/tmp')
    formData.serverName = 'changed.local'

    const exported = {
      version: '1.0',
      currentPlatform: 'linux',
      nginxInstallPath: '/opt/qa-rt',
      currentType: 'basic',
      formData: { ...formData, serverName: 'qa-rt.local' },
      accordions: { basic: true }
    }
    const file = new File([JSON.stringify(exported)], 'nginx-config-export.json', {
      type: 'application/json'
    })

    await importFile(wrapper, file)

    expect(stateValue(state, 'nginxInstallPath')).toBe('/opt/qa-rt')
    expect(stateValue(state, 'formData').serverName).toBe('qa-rt.local')
    expect(wrapper.get('.validation-message').text()).toContain(
      '已导入配置项目“nginx-config-export.json”'
    )
    wrapper.unmount()
  })

  it('rejects a raw .conf file without clearing the current form', async () => {
    const wrapper = mount(NginxConfig, { props: { visible: true } })
    const state = wrapper.vm.$.setupState
    const formData = stateValue(state, 'formData')

    setStateValue(state, 'nginxInstallPath', '/opt/qa-rt')
    formData.serverName = 'qa-rt.local'

    await importFile(wrapper, new File(['server { listen 80; }'], 'nginx.conf'))

    expect(stateValue(state, 'nginxInstallPath')).toBe('/opt/qa-rt')
    expect(stateValue(state, 'formData').serverName).toBe('qa-rt.local')
    expect(wrapper.get('.validation-message').text()).toContain('不支持直接导入 .conf 文件')
    wrapper.unmount()
  })

  it('blocks download when the generated config is invalid', async () => {
    const wrapper = mount(NginxConfig, { props: { visible: true } })
    const state = wrapper.vm.$.setupState
    const clickSpy = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {})

    state.downloadConfig()
    await wrapper.vm.$nextTick()

    expect(wrapper.get('.validation-message').text()).toContain('无法下载')
    expect(wrapper.get('.validation-message').text()).toContain('服务器名称不能为空')
    expect(clickSpy).not.toHaveBeenCalled()
    clickSpy.mockRestore()
    wrapper.unmount()
  })

  it('blocks project export when the server name is empty', async () => {
    const wrapper = mount(NginxConfig, { props: { visible: true } })
    const state = wrapper.vm.$.setupState
    const formData = stateValue(state, 'formData')
    const clickSpy = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {})
    const messageSpy = vi.spyOn(ElMessage, 'error').mockImplementation(() => {})

    setStateValue(state, 'nginxInstallPath', '')
    formData.serverName = ''
    state.exportConfig()
    await wrapper.vm.$nextTick()

    const message = wrapper.get('.validation-message').text()
    expect(message).toContain('无法导出')
    expect(message).toContain('服务器名称不能为空')
    expect(messageSpy).toHaveBeenCalledWith(expect.stringContaining('无法导出'))
    expect(clickSpy).not.toHaveBeenCalled()
    messageSpy.mockRestore()
    clickSpy.mockRestore()
    wrapper.unmount()
  })

  it('exports with the default install path when the path is left empty', async () => {
    const wrapper = mount(NginxConfig, { props: { visible: true } })
    const state = wrapper.vm.$.setupState
    const formData = stateValue(state, 'formData')
    const clickSpy = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {})
    const createSpy = vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:nginx-export')
    const revokeSpy = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {})

    setStateValue(state, 'nginxInstallPath', '')
    formData.serverName = 'qa.local'
    state.exportConfig()
    await wrapper.vm.$nextTick()

    expect(wrapper.get('.validation-message').text()).toContain('配置已导出')
    expect(clickSpy).toHaveBeenCalledTimes(1)
    expect(createSpy).toHaveBeenCalled()
    expect(revokeSpy).not.toHaveBeenCalled()
    createSpy.mockRestore()
    revokeSpy.mockRestore()
    clickSpy.mockRestore()
    wrapper.unmount()
  })
})
