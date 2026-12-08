import { mount } from '@vue/test-utils'
import { afterEach, describe, expect, it, vi } from 'vitest'
import EmptyState from './EmptyState.vue'

describe('EmptyState idle canvas', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it('renders the idle board and emits a starter prompt', async () => {
    const wrapper = mount(EmptyState)

    expect(wrapper.get('.idle-title').text()).toBe('从一句需求开始')
    expect(wrapper.findAll('.idle-card')).toHaveLength(4)

    await wrapper.findAll('.idle-card')[0].trigger('click')
    expect(wrapper.emitted('quick-prompt')[0][0]).toContain('快速排序')
  })

  it('hides desktop keyboard hints on touch-only devices', () => {
    const matchMedia = vi.fn(() => ({ matches: true }))
    vi.stubGlobal('matchMedia', matchMedia)

    const wrapper = mount(EmptyState)

    expect(matchMedia).toHaveBeenCalledWith('(hover: none) and (pointer: coarse)')
    expect(wrapper.find('.idle-hint').exists()).toBe(false)
    expect(wrapper.findAll('.idle-card')).toHaveLength(4)
    wrapper.unmount()
  })
})
