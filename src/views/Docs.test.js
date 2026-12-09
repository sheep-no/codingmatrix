import { flushPromises, mount } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { nextTick } from 'vue'
import Docs from './Docs.vue'

function mountDocs() {
  return mount(Docs, {
    global: {
      stubs: {
        'router-link': { template: '<a href="/"><slot /></a>' }
      }
    }
  })
}

describe('Docs workbench guide', () => {
  beforeEach(() => {
    global.IntersectionObserver = class {
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    Object.defineProperty(HTMLElement.prototype, 'scrollTo', {
      configurable: true,
      value: vi.fn()
    })
  })

  afterEach(() => {
    vi.clearAllMocks()
    delete navigator.clipboard
  })

  it('keeps unique section ids for every sidebar link', () => {
    const wrapper = mountDocs()
    const hrefs = wrapper.findAll('.aside-link').map((link) => link.attributes('href').slice(1))
    const sectionIds = wrapper.findAll('section.section').map((section) => section.attributes('id'))

    expect(hrefs.length).toBeGreaterThan(0)
    expect(new Set(sectionIds).size).toBe(sectionIds.length)
    hrefs.forEach((id) => expect(sectionIds).toContain(id))
  })

  it('describes the current workbench instead of the old agent brochure', () => {
    const wrapper = mountDocs()
    const text = wrapper.text()

    expect(text).toContain('智能工作台')
    expect(text).toContain('硅基流动')
    expect(text).toContain('按需联网')
    expect(text).toContain('PPT 生成')
    expect(text).toContain('虚拟角色')
    expect(text).not.toContain('虚拟姬')
    expect(text).not.toContain('Docker 配置')
    expect(text).not.toContain('临时工作流')
    expect(text).toContain('Kolors')
    expect(text).toContain('Nginx 配置')
    expect(text.includes('Architect Agent')).toBe(false)
    expect(text.includes('GirlAI')).toBe(false)
  })
})

describe('Docs expandable cards', () => {
  beforeEach(() => {
    global.IntersectionObserver = class {
      observe() {}
      unobserve() {}
      disconnect() {}
    }
  })

  it('opens the FAQ answer on a single click', async () => {
    const wrapper = mountDocs()
    const trigger = wrapper.findAll('#faq .expand-trigger')[0]

    await trigger.trigger('click')
    expect(trigger.attributes('aria-expanded')).toBe('true')
    expect(wrapper.findAll('#faq .expand-body')).toHaveLength(1)
  })

  it('opens the FAQ when the browser drops the click after pointerdown', async () => {
    vi.useFakeTimers()
    const wrapper = mountDocs()
    const trigger = wrapper.findAll('#faq .expand-trigger')[0]

    const down = new Event('pointerdown', { bubbles: true })
    Object.assign(down, { button: 0, isPrimary: true, pointerType: 'mouse', clientX: 10, clientY: 10 })
    trigger.element.dispatchEvent(down)
    window.dispatchEvent(new Event('pointerup'))
    vi.runAllTimers()
    await wrapper.vm.$nextTick()

    expect(trigger.attributes('aria-expanded')).toBe('true')
    expect(wrapper.findAll('#faq .expand-body')).toHaveLength(1)
    vi.useRealTimers()
  })

  it('keeps the FAQ answer open when the trigger is double clicked', async () => {
    vi.useFakeTimers()
    const wrapper = mountDocs()
    const trigger = wrapper.findAll('#faq .expand-trigger')[0]

    await trigger.trigger('click')
    await trigger.trigger('click')

    expect(trigger.attributes('aria-expanded')).toBe('true')
    expect(wrapper.findAll('#faq .expand-body')).toHaveLength(1)
    vi.useRealTimers()
  })

  it('provides the skip-link target on the docs main region', () => {
    const wrapper = mountDocs()

    expect(wrapper.get('main').attributes('id')).toBe('main-content')
    wrapper.unmount()
  })

  it('explains that custom providers can replace the built-in key requirement', async () => {
    const wrapper = mountDocs()
    const trigger = wrapper
      .findAll('.expand-trigger')
      .find(button => button.text().includes('为什么一提问就让我去设置'))

    await trigger.trigger('click')

    expect(trigger.element.parentElement.textContent).toContain('自定义供应商')
    wrapper.unmount()
  })

  it('copies deployment commands from each code block', async () => {
    const writeText = vi.fn().mockResolvedValue()
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText }
    })
    const wrapper = mountDocs()
    const buttons = wrapper.findAll('.copy-code-btn')

    expect(buttons).toHaveLength(2)
    await buttons[0].trigger('click')
    await flushPromises()

    expect(writeText).toHaveBeenCalledWith(expect.stringContaining('uvicorn app.main:app --reload'))
    expect(buttons[0].text()).toBe('已复制')
    expect(buttons[0].attributes('aria-label')).toBe('代码已复制')
    wrapper.unmount()
  })
})
