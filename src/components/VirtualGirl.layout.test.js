import { flushPromises, mount } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const apiMock = vi.hoisted(() => ({
  getCustomCharacters: vi.fn().mockResolvedValue({ characters: [] }),
  getGirlAiHistory: vi.fn().mockResolvedValue({ records: [], total: 0, has_more: false }),
  getCompanionState: vi.fn().mockResolvedValue({}),
  getCompanionMemories: vi.fn().mockResolvedValue({ memories: [] }),
  sendGirlAiMessage: vi.fn(),
  deleteGirlAiHistory: vi.fn(),
  searchGirlAiHistory: vi.fn(),
  createCustomCharacter: vi.fn()
}))

vi.mock('@/utils/api/index', () => ({ api: apiMock }))
vi.mock('@/stores/user', () => ({
  useUserStore: () => ({ email: 't@example.com', username: 't' })
}))
vi.mock('@/stores/apikey', () => ({
  useApiKeyStore: () => ({ siliconflowKey: null })
}))
vi.mock('@/composables/useGirlAiCompanion', () => ({
  useGirlAiCompanion: () => ({
    state: {
      emotion: { label: 'neutral' },
      intent: { label: 'unknown' },
      memories: [],
      degradedCapabilities: []
    },
    loadState: vi.fn().mockResolvedValue({}),
    loadMemories: vi.fn().mockResolvedValue({}),
    sendTurn: vi.fn(),
    confirmMemory: vi.fn(),
    deleteMemory: vi.fn()
  })
}))
vi.mock('@/composables/useDialogA11y', () => ({
  useDialogA11y: vi.fn()
}))
vi.mock('element-plus', () => ({
  ElMessage: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), info: vi.fn() },
  ElMessageBox: { confirm: vi.fn() }
}))

import VirtualGirl from './VirtualGirl.vue'

function mountWindow(width = 390, height = 844) {
  vi.stubGlobal('innerWidth', width)
  vi.stubGlobal('innerHeight', height)
  return mount(VirtualGirl, {
    props: { visible: true },
    global: { stubs: { Teleport: true } }
  })
}

describe('VirtualGirl viewport fitting', () => {
  beforeEach(() => {
    localStorage.clear()
  })

  afterEach(() => {
    vi.unstubAllGlobals()
    vi.restoreAllMocks()
    localStorage.clear()
  })

  it('shrinks the window to stay inside a narrow viewport', async () => {
    const wrapper = mountWindow(390, 844)
    await flushPromises()

    const style = wrapper.get('.virtual-girl-window').attributes('style')
    expect(style).toContain('width: 358px')
    expect(style).toContain('left: 16px')
    wrapper.unmount()
  })

  it('keeps the default size on desktop', async () => {
    const wrapper = mountWindow(1440, 900)
    await flushPromises()

    const style = wrapper.get('.virtual-girl-window').attributes('style')
    expect(style).toContain('width: 460px')
    wrapper.unmount()
  })

  it('does not auto-hide the window while it sits inside the viewport', async () => {
    const wrapper = mountWindow(390, 844)
    await flushPromises()

    document.dispatchEvent(new MouseEvent('mousemove', { clientX: 180, clientY: 400 }))
    await flushPromises()

    expect(wrapper.find('.autohide-sidebar').exists()).toBe(false)
    wrapper.unmount()
  })

  it('labels the companion as a virtual character', async () => {
    const wrapper = mountWindow(390, 844)
    await flushPromises()

    expect(wrapper.text()).toContain('虚拟角色')
    expect(wrapper.text()).not.toContain('虚拟姬')
    wrapper.unmount()
  })
})
