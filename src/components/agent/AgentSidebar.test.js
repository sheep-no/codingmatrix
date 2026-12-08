import { mount } from '@vue/test-utils'
import { describe, expect, it } from 'vitest'
import AgentSidebar from './AgentSidebar.vue'

const baseProps = {
  sessions: [{ id: 'session-1', mode: 'history', prompt: '生成一个登录页面', filesCount: 2, timestamp: Date.now() }],
  sessionId: '',
  hasFiles: true,
  fileCount: 1,
  categories: [{ name: '源代码', icon: '', expanded: true, files: [{ path: 'src/main.js' }] }]
}

describe('AgentSidebar accessibility', () => {
  it('supports keyboard session switching and native file controls', async () => {
    const wrapper = mount(AgentSidebar, { props: baseProps })

    await wrapper.find('.session-item').trigger('keydown', { key: 'Enter' })

    expect(wrapper.emitted('switch-session')).toEqual([['session-1']])
    expect(wrapper.find('.category-header').element.tagName).toBe('BUTTON')
    expect(wrapper.find('.category-header').attributes('aria-expanded')).toBe('true')
    expect(wrapper.find('.file-item').element.tagName).toBe('BUTTON')
    expect(wrapper.find('.workbench-nav').exists()).toBe(false)
    expect(wrapper.find('.session-lifecycle').exists()).toBe(false)
    expect(wrapper.find('.session-mode').text()).toBe('生成一个登录页面')

    await wrapper.find('.session-delete').trigger('click')
    expect(wrapper.emitted('delete-session')).toEqual([['session-1']])
    expect(wrapper.find('.session-delete').attributes('aria-label')).toBe('永久删除项目')
  })

  it('shows six skills first and expands to the full list', async () => {
    const userSkills = Array.from({ length: 8 }, (_, index) => ({ name: `skill-${index + 1}` }))
    const wrapper = mount(AgentSidebar, { props: { ...baseProps, userSkills } })

    expect(wrapper.findAll('.skill-item')).toHaveLength(6)
    expect(wrapper.get('.skills-toggle').text()).toBe('查看全部 (8)')

    await wrapper.get('.skills-toggle').trigger('click')
    expect(wrapper.findAll('.skill-item')).toHaveLength(8)
    expect(wrapper.get('.skills-toggle').text()).toBe('收起')
  })
})
