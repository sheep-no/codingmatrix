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

  it('无历史偏好时默认只激活白天选项', () => {
    const wrapper = mount(ThemeSwitcher)

    expect(wrapper.findAll('.theme-btn.active')).toHaveLength(1)
    expect(wrapper.get('.theme-btn.active').attributes('aria-label')).toBe('白天')
    wrapper.unmount()
  })

  it('切换到夜晚后只保留一个激活选项并应用暗色主题', async () => {
    const wrapper = mount(ThemeSwitcher)

    await wrapper.get('.theme-btn[aria-label="夜晚"]').trigger('click')

    expect(wrapper.findAll('.theme-btn.active')).toHaveLength(1)
    expect(wrapper.get('.theme-btn.active').attributes('aria-label')).toBe('夜晚')
    expect(document.documentElement.classList.contains('theme-dark')).toBe(true)
    wrapper.unmount()
  })
})
