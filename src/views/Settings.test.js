import { mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { computed, ref } from 'vue'

const routeRef = { query: {} }
const isSuperUserRef = ref(true)

vi.mock('vue-router', () => ({ useRoute: () => routeRef }))
vi.mock('@/stores/user', () => ({
  useUserStore: () => ({ isSuperUser: computed(() => isSuperUserRef.value) })
}))
vi.mock('@/components/settings/DynamicProviderManager.vue', () => ({ default: { template: '<div />' } }))
vi.mock('@/components/settings/APIKeyManager.vue', () => ({ default: { template: '<div />' } }))
vi.mock('@/components/settings/AgentModelConfig.vue', () => ({ default: { template: '<div />' } }))
vi.mock('@/components/settings/AdminModelManager.vue', () => ({ default: { template: '<div />' } }))
vi.mock('@/components/settings/UnifiedModelConfig.vue', () => ({ default: { template: '<div />' } }))
vi.mock('@/components/GithubConfigPanel.vue', () => ({ default: { template: '<div />' } }))

import Settings from './Settings.vue'

function mountSettings() {
  return mount(Settings)
}

describe('Settings tabs', () => {
  beforeEach(() => {
    isSuperUserRef.value = true
    routeRef.query = {}
  })

  it('renders a scroll hint for the horizontally scrollable tab bar', () => {
    const wrapper = mountSettings()

    expect(wrapper.find('.settings-tabs-wrap').exists()).toBe(true)
    expect(wrapper.find('.settings-tabs').attributes('role')).toBe('tablist')
    expect(wrapper.find('.tabs-scroll-hint').text()).toContain('左右滑动查看更多')
  })

  it('keeps the tablist and hint inside one wrapper so the hint scrolls away with no layout jump', () => {
    const wrapper = mountSettings()
    const wrap = wrapper.find('.settings-tabs-wrap')

    expect(wrap.find('.settings-tabs').exists()).toBe(true)
    expect(wrap.find('.tabs-scroll-hint').exists()).toBe(true)
  })

  it('switches the active panel when clicking a tab', async () => {
    const wrapper = mountSettings()

    await wrapper.find('#settings-tab-apikey').trigger('click')

    expect(wrapper.find('#settings-tab-apikey').classes()).toContain('active')
  })
})
