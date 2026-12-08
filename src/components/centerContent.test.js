import { mount, shallowMount } from '@vue/test-utils'
import { nextTick } from 'vue'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import CenterContent from './centerContent.vue'
import MessageList from './chat/MessageList.vue'

vi.mock('@/utils/api/index', () => ({ api: {} }))

describe('chat resize scrolling', () => {
  let wrapper
  let container
  let height
  let top
  let writes

  beforeEach(async () => {
    vi.useFakeTimers()
    vi.stubGlobal('indexedDB', { open: () => ({}) })
    vi.stubGlobal('requestAnimationFrame', vi.fn(() => 1))
    vi.stubGlobal('cancelAnimationFrame', vi.fn())
    wrapper = shallowMount(CenterContent, {
      props: {
        conversationId: 'temp_a',
        hasMoreHistory: false,
        conversationHistory: Array.from({ length: 80 }, (_, id) => ({ id, prompt: 'hello' }))
      }
    })
    container = wrapper.get('.messages-container').element
    expect(container.tagName).toBe('SECTION')
    height = 18000
    top = height - 500
    writes = []
    Object.defineProperties(container, {
      clientHeight: { configurable: true, get: () => 500 },
      scrollHeight: { configurable: true, get: () => height },
      scrollTop: {
        configurable: true,
        get: () => top,
        set: value => { writes.push(value); top = Math.min(value, height - 500) }
      }
    })
    await nextTick()
  })

  afterEach(() => {
    wrapper.unmount()
    vi.clearAllTimers()
    vi.useRealTimers()
    vi.unstubAllGlobals()
  })

  const resize = (key = 0, height = 600) => {
    wrapper.findComponent(MessageList).vm.$emit('item-resize', { key, height })
  }

  it('follows the growing bottom after a message is measured', async () => {
    height += 400
    resize()
    await nextTick()
    expect(top).toBe(height - 500)
    expect(writes).toContain(height)
  })

  it('preserves measured heights across loaded transitions and resets on conversation change', async () => {
    top = 0
    container.dispatchEvent(new Event('scroll'))
    resize()
    await nextTick()
    await nextTick()
    const spacers = () => wrapper.findAll('.virtual-spacer').map(node => node.attributes('style'))
    const measured = spacers()
    expect(measured).toEqual(['height: 0px;', 'height: 16576px;'])
    await wrapper.setProps({ historyItem: { conversation_id: 'temp_a' } })
    await vi.advanceTimersByTimeAsync(100)
    expect(spacers()).toEqual(measured)
    await wrapper.setProps({ historyItem: { conversation_id: 'temp_a', title: 'updated' } })
    await vi.advanceTimersByTimeAsync(100)
    expect(spacers()).toEqual(measured)
    await wrapper.setProps({ conversationId: 'temp_b' })
    expect(spacers()).not.toEqual(measured)
  })

  it('cancels a pending bottom adjustment when the conversation changes', async () => {
    resize()
    await wrapper.setProps({ conversationId: 'temp_b' })
    await nextTick()
    expect(writes).toEqual([])
  })

  it('respects an upward scroll before the animation frame runs', async () => {
    resize()
    top -= 300
    container.dispatchEvent(new Event('scroll'))
    await nextTick()
    expect(writes).toEqual([])
    await vi.advanceTimersByTimeAsync(2100)
    resize(1)
    await nextTick()
    expect(writes).toEqual([])
  })

  it('respects a changed scroll position even before the scroll event arrives', async () => {
    resize()
    top -= 300
    await nextTick()
    expect(writes).toEqual([])
  })

  it('resumes following when the user returns to the bottom', async () => {
    top -= 300
    container.dispatchEvent(new Event('scroll'))
    top = height - 500
    container.dispatchEvent(new Event('scroll'))
    height += 400
    resize()
    await nextTick()
    expect(top).toBe(height - 500)
  })
})

describe('chat source rendering', () => {
  it('renders file sources as text and web sources as links', async () => {
    const wrapper = mount(CenterContent, {
      props: { conversationId: '1', conversationHistory: [{ id: 1, prompt: 'q', response: 'a', sources: [
        { kind: 'file', title: 'notes.txt' },
        { kind: 'web', title: 'Docs', url: 'https://example.com', snippet: 'reference' }
      ] }] },
      global: { stubs: { MessageList: { template: '<div><slot :message="messages[0]" /></div>', props: ['messages'] } } }
    })
    expect(wrapper.findAll('.chat-sources span').map(node => node.text())).toContain('notes.txt')
    expect(wrapper.findAll('.chat-sources span').some(node => node.element.tagName === 'SPAN')).toBe(true)
    expect(wrapper.get('.chat-sources a').attributes('href')).toBe('https://example.com')
    expect(wrapper.text()).toContain('reference')
    wrapper.unmount()
  })

  it('places user and assistant turns in distinct conversation columns', async () => {
    const wrapper = mount(CenterContent, {
      props: {
        conversationId: 'layout',
        conversationHistory: [{
          id: 2,
          prompt: '解释闭包',
          response: '闭包会记住外层作用域。',
          model: 'demo-model',
          usage: { total_tokens: 42 }
        }]
      },
      global: { stubs: { MessageList: { template: '<div><slot :message="messages[0]" /></div>', props: ['messages'] } } }
    })
    expect(wrapper.get('.message-user').classes()).toContain('message-user')
    expect(wrapper.get('.message-ai .sender-ai').text()).toBe('CodingMatrix')
    expect(wrapper.get('.user-text').text()).toContain('解释闭包')
    expect(wrapper.get('.message-meta').text()).toContain('demo-model')
    expect(wrapper.get('.message-meta').text()).toContain('42 tokens')
    wrapper.unmount()
  })

  it('marks repeated answers to the same prompt as versions', () => {
    vi.stubGlobal('indexedDB', { open: () => ({}) })
    const wrapper = mount(CenterContent, {
      props: {
        conversationId: 'versions',
        conversationHistory: [
          { id: 11, prompt: '解释闭包', response: '第一版回答' },
          { id: 12, prompt: '解释闭包', response: '第二版回答' }
        ]
      },
      global: { stubs: { MessageList: { template: '<div><slot v-for="message in messages" :key="message.id" :message="message" /></div>', props: ['messages'] } } }
    })

    expect(wrapper.findAll('.message-version').map(node => node.text())).toEqual([
      '回答 1/2',
      '回答 2/2'
    ])
    wrapper.unmount()
    vi.unstubAllGlobals()
  })
})

describe('assistant reply actions', () => {
  const mountReply = () => mount(CenterContent, {
    props: {
      conversationId: 'reply',
      conversationHistory: [{ id: 7, prompt: '解释闭包', response: '闭包会记住外层作用域。' }]
    },
    global: { stubs: { MessageList: { template: '<div><slot :message="messages[0]" /></div>', props: ['messages'] } } }
  })

  afterEach(() => {
    vi.restoreAllMocks()
    delete navigator.clipboard
  })

  it('regenerates an assistant answer from its prompt', async () => {
    const wrapper = mountReply()
    const button = wrapper.findAll('.message-reply-btn').find(item => item.text().includes('重新生成'))
    expect(button).toBeTruthy()
    await button.trigger('click')
    expect(wrapper.emitted('regenerate-message')).toHaveLength(1)
    expect(wrapper.emitted('regenerate-message')[0][0]).toMatchObject({ id: 7, prompt: '解释闭包' })
    wrapper.unmount()
  })

  it('copies the assistant answer and confirms the action', async () => {
    vi.stubGlobal('isSecureContext', true)
    const writeText = vi.fn().mockResolvedValue()
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } })
    const wrapper = mountReply()
    const button = wrapper.findAll('.message-reply-btn').find(item => item.text().includes('复制'))
    await button.trigger('click')
    await new Promise(resolve => setTimeout(resolve, 0))
    expect(writeText).toHaveBeenCalledWith('闭包会记住外层作用域。')
    expect(button.text()).toContain('已复制')
    wrapper.unmount()
  })
})

describe('code block copy', () => {
  const CODE_RESPONSE = '示例：\n\n```js\nconst answer = 42\n```\n'
  let execCommand

  beforeEach(() => {
    // jsdom 未实现 execCommand，按需注入以便观察降级路径
    execCommand = vi.fn()
    Object.defineProperty(document, 'execCommand', {
      configurable: true,
      writable: true,
      value: execCommand,
    })
  })

  const mountWithCode = () => mount(CenterContent, {
    props: {
      conversationId: 'copy',
      conversationHistory: [{ id: 1, prompt: '给一段代码', response: CODE_RESPONSE }]
    },
    global: { stubs: { MessageList: { template: '<div><slot :message="messages[0]" /></div>', props: ['messages'] } } }
  })

  afterEach(() => {
    vi.unstubAllGlobals()
    vi.restoreAllMocks()
    delete navigator.clipboard
    delete document.execCommand
  })

  it('falls back to execCommand when the Clipboard API rejects', async () => {
    vi.stubGlobal('isSecureContext', true)
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText: vi.fn().mockRejectedValue(new Error('NotAllowedError')) },
    })
    execCommand.mockReturnValue(true)

    const wrapper = mountWithCode()
    await nextTick()
    await nextTick()

    const button = wrapper.get('.copy-button')
    await button.trigger('click')
    await new Promise(resolve => setTimeout(resolve, 0))

    expect(execCommand).toHaveBeenCalledWith('copy')
    expect(button.text()).toContain('已复制')
    expect(document.querySelector('textarea')).toBeNull()
    wrapper.unmount()
  })

  it('reports failure when both clipboard paths are rejected', async () => {
    vi.stubGlobal('isSecureContext', false)
    execCommand.mockReturnValue(false)

    const wrapper = mountWithCode()
    await nextTick()
    await nextTick()

    const button = wrapper.get('.copy-button')
    await button.trigger('click')
    await new Promise(resolve => setTimeout(resolve, 0))

    expect(execCommand).toHaveBeenCalledWith('copy')
    expect(button.text()).toContain('复制失败')
    expect(document.querySelector('textarea')).toBeNull()
    wrapper.unmount()
  })
})
