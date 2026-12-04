import { mount } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { nextTick } from 'vue'
import Docs from './Docs.vue'

function mountDocs(options = {}) {
  return mount(Docs, {
    ...options,
    global: {
      stubs: {
        'router-link': { template: '<a href="/"><slot /></a>' }
      }
    }
  })
}

describe('Docs workbench guide', () => {
  beforeEach(() => {
    window.history.replaceState(null, '', '/docs')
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
    expect(text).toContain('虚拟姬')
    expect(text).toContain('Kolors')
    expect(text).toContain('Nginx 配置')
    expect(text.includes('Architect Agent')).toBe(false)
    expect(text.includes('GirlAI')).toBe(false)
  })

  it('scrolls to the section from the initial hash', async () => {
    window.history.replaceState(null, '', '/docs#security')
    const wrapper = mountDocs({ attachTo: document.body })

    await nextTick()
    await nextTick()

    expect(HTMLElement.prototype.scrollTo).toHaveBeenCalled()
    expect(wrapper.find('a[href="#security"]').classes()).toContain('active')
    wrapper.unmount()
  })

  it('updates the address hash when a sidebar link is clicked', async () => {
    const wrapper = mountDocs({ attachTo: document.body })

    await wrapper.find('a[href="#security"]').trigger('click')

    expect(window.location.hash).toBe('#security')
    expect(HTMLElement.prototype.scrollTo).toHaveBeenCalled()
    wrapper.unmount()
  })
})
