import { mount } from '@vue/test-utils'
import { afterEach, describe, expect, it } from 'vitest'

import SettingsModal from './SettingsModal.vue'

const baseProps = {
  modelValue: true,
  settings: {},
  concurrentLimits: {},
  cacheStats: {}
}

afterEach(() => {
  document.body.innerHTML = ''
})

describe('SettingsModal API Key 状态文案', () => {
  it('asks for configuration when no usable key is detected', () => {
    const wrapper = mount(SettingsModal, { props: { ...baseProps, hasAgentKey: false } })
    const text = document.body.textContent

    expect(text).toContain('项目生成需要 SiliconFlow API Key')
    expect(text).not.toContain('已检测到可用的 API Key')
    wrapper.unmount()
  })

  it('confirms the available key instead of asking for configuration', () => {
    const wrapper = mount(SettingsModal, { props: { ...baseProps, hasAgentKey: true } })
    const text = document.body.textContent

    expect(text).toContain('已检测到可用的 API Key')
    expect(text).not.toContain('项目生成需要 SiliconFlow API Key')
    wrapper.unmount()
  })
})
