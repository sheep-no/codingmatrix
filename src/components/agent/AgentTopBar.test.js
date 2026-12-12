import { mount } from '@vue/test-utils'
import { describe, expect, it } from 'vitest'
import AgentTopBar from './AgentTopBar.vue'

describe('AgentTopBar token copy', () => {
  it('uses the same tokens label as chat answer usage', () => {
    const wrapper = mount(AgentTopBar, {
      props: {
        costData: {
          totalTokens: 318,
          totalCostUsd: 0.01,
          tokensPerSecond: 42
        }
      }
    })

    expect(wrapper.get('.cost-tokens').text()).toBe('318 tokens')
    expect(wrapper.get('.cost-speed').text()).toBe('42 tokens/秒')
    expect(wrapper.text()).not.toContain('Token/令牌')

    wrapper.unmount()
  })
})
