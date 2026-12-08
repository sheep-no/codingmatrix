import { mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import ThemeSwitcher from './ThemeSwitcher.vue'

describe('ThemeSwitcher', () => {
  beforeEach(() => {
    localStorage.clear()
    document.documentElement.className = ''
    vi.stubGlobal('matchMedia', vi.fn().mockReturnValue({
      matches: false,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn()
    }))
  })

  it('无历史偏好时只激活跟随系统选项', () => {
    const wrapper = mount(ThemeSwitcher)

    expect(wrapper.findAll('.theme-btn.active')).toHaveLength(1)
    expect(wrapper.get('.theme-btn.active').attributes('aria-label')).toBe('跟随系统')
    expect(wrapper.findAll('.theme-btn span').map(node => node.text())).toEqual(['浅色', '深色', '跟随'])
    wrapper.unmount()
  })

  it('切换主题后只保留一个激活选项', async () => {
    const wrapper = mount(ThemeSwitcher)

    await wrapper.get('.theme-btn[aria-label="深色"]').trigger('click')

    expect(wrapper.findAll('.theme-btn.active')).toHaveLength(1)
    expect(wrapper.get('.theme-btn.active').attributes('aria-label')).toBe('深色')
    expect(document.documentElement.classList.contains('theme-dark')).toBe(true)
    wrapper.unmount()
  })
})
