import { mount } from '@vue/test-utils'
import { describe, expect, it } from 'vitest'
import HistoryItem from './HistoryItem.vue'

describe('HistoryItem', () => {
  it('renders untrusted titles as text while preserving highlights', () => {
    const wrapper = mount(HistoryItem, {
      props: {
        item: { title: '<img src=x onerror=alert(1)> hello' },
        searchKeyword: 'hello'
      }
    })

    expect(wrapper.find('img').exists()).toBe(false)
    expect(wrapper.find('mark').text()).toBe('hello')
    expect(wrapper.text()).toContain('<img src=x onerror=alert(1)>')
  })

  it('abbreviates long titles and shows the conversation time', () => {
    const wrapper = mount(HistoryItem, {
      props: {
        item: {
          title: '超长输入测试'.repeat(20),
          created_at: '2026-12-05T10:43:34Z'
        }
      }
    })

    expect(wrapper.get('.item-text').text().length).toBeLessThanOrEqual(37)
    expect(wrapper.get('.item-text').text().endsWith('…')).toBe(true)
    expect(wrapper.get('.item-time').text()).toMatch(/\d{2}-\d{2} \d{2}:\d{2}/)
  })
})
