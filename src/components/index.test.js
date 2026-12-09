import { createPinia, setActivePinia } from 'pinia'
import { flushPromises, shallowMount } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const offlineQueue = vi.hoisted(() => ({
  isOnline: { value: true },
  queueMessage: vi.fn(),
  setSendCallback: vi.fn()
}))

const shortcutHandlers = vi.hoisted(() => new Map())

vi.mock('@/composables/useKeyboardShortcuts', () => ({
  useKeyboardShortcuts: () => ({
    register: (shortcut, handler) => {
      shortcutHandlers.set(shortcut, handler)
      return () => shortcutHandlers.delete(shortcut)
    }
  })
}))
vi.mock('@/composables/useOfflineQueue', () => ({
  useOfflineQueue: () => offlineQueue
}))
vi.mock('@/utils/api/index', () => ({ api: { post: vi.fn(), stream: vi.fn() } }))

const routeMock = vi.hoisted(() => ({ query: {} }))
const routerMock = vi.hoisted(() => ({ push: vi.fn(), replace: vi.fn() }))
vi.mock('vue-router', () => ({
  useRoute: () => routeMock,
  useRouter: () => routerMock
}))

import HomeWorkspace from './index.vue'
import Bottominput from './bottominput.vue'
import { api } from '@/utils/api/index'
import { streamManager } from '@/utils/streamManager'

let wrapper

const LeftlistStub = {
  inheritAttrs: false,
  template: '<aside id="leftlist" v-bind="$attrs"><button type="button">新建会话</button></aside>'
}

function mountHomeWorkspace() {
  return shallowMount(HomeWorkspace, {
    attachTo: document.body,
    global: {
      plugins: [createPinia()],
      stubs: {
        ErrorBoundary: { template: '<div><slot /></div>' },
        Leftlist: LeftlistStub,
        ToastContainer: true
      },
      mocks: { $router: { push: vi.fn() } }
    }
  })
}

describe('首页工作台响应式导航', () => {
  beforeEach(() => {
    localStorage.clear()
    setActivePinia(createPinia())
    api.post.mockClear()
    api.stream.mockClear()
    offlineQueue.isOnline.value = true
    offlineQueue.queueMessage.mockClear()
    offlineQueue.setSendCallback.mockClear()
    routeMock.query = {}
    routerMock.push.mockClear()
    routerMock.replace.mockClear()
    shortcutHandlers.clear()
  })

  afterEach(() => {
    wrapper?.unmount()
    wrapper = null
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })

  it('提供主工作区、输入区和移动导航入口', () => {
    wrapper = mountHomeWorkspace()

    expect(wrapper.get('.main-content').attributes('role')).toBe('main')
    expect(wrapper.get('.main-content').attributes('id')).toBe('main-content')
    expect(wrapper.get('.main-content').attributes('tabindex')).toBe('-1')
    expect(wrapper.get('.bottom-wrapper').attributes('aria-label')).toBe('消息输入区')
    expect(wrapper.get('.mobile-home-menu').attributes('aria-label')).toBe('打开主导航')
    expect(wrapper.get('#leftlist').classes()).not.toContain('mobile-home-drawer-open')
    expect(wrapper.findComponent({ name: 'MessageEditor' }).exists()).toBe(false)
    expect(wrapper.findComponent({ name: 'KeyboardShortcutsHelp' }).exists()).toBe(false)
  })

  it('桌面视口不渲染移动工具条，避免留下不可见的「导航」按钮', () => {
    vi.stubGlobal('matchMedia', query => ({
      matches: false,
      media: query,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn()
    }))
    wrapper = mountHomeWorkspace()

    expect(wrapper.find('.mobile-home-toolbar').exists()).toBe(false)
    expect(wrapper.find('.mobile-home-menu').exists()).toBe(false)
    expect(wrapper.find('#leftlist').exists()).toBe(true)
  })

  it('保留搜索失败提示并显示随后回答的真实模型', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.currentConversationId = '1'
    state.conversationHistory = [{ prompt: 'q' }]
    state.conversationHistoryMap.set('1', [{ prompt: 'q' }])
    state.handleChatStream({ stage: 'searching', status: 'started' }, '1', 0, {})
    expect(state.conversationHistory[0].chatStage).toBe('正在搜索资料')
    state.handleChatStream({ stage: 'searching', status: 'failed', error: '搜索暂不可用' }, '1', 0, {})
    expect(state.conversationHistory[0].chatStage).toBe('')
    state.handleChatStream({ stage: 'answering', status: 'started', model: 'reasoning-model', sources: [] }, '1', 0, {})
    expect(state.conversationHistory[0].warnings).toEqual(['搜索暂不可用'])
    expect(state.conversationHistory[0].model).toBe('reasoning-model')
  })

  it('搜索无结果时接收后端标记，供回答头部显示未核实提示', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.currentConversationId = '1'
    state.conversationHistory = [{ prompt: '人工智能最近的进展有哪些？' }]
    state.conversationHistoryMap.set('1', [{ prompt: '人工智能最近的进展有哪些？' }])

    state.handleChatStream(
      {
        stage: 'answering',
        status: 'started',
        model: 'reasoning-model',
        sources: [],
        search_unavailable: true
      },
      '1',
      0,
      {}
    )

    expect(state.conversationHistory[0].searchUnavailable).toBe(true)
    expect(state.conversationHistoryMap.get('1')[0].searchUnavailable).toBe(true)
  })

  it('断网时消息进入离线队列且不发起请求（FESTATE-02）', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
    vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(true)

    offlineQueue.isOnline.value = false
    await state.handleSendMessage({ prompt: 'offline-q' })

    expect(offlineQueue.queueMessage).toHaveBeenCalledWith({ prompt: 'offline-q' })
    expect(api.stream).not.toHaveBeenCalled()
  })

  it('发送前以后端记录为准，已配置则正常发送', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
    vi.spyOn(state.apiKeyStore, 'ensureSynced').mockImplementation(async () => {
      state.apiKeyStore.tokens.push({
        provider: 'siliconflow',
        token: 'server-token',
        enabled: true,
        expires_at: new Date(Date.now() + 3600000).toISOString()
      })
      return state.apiKeyStore.tokens
    })
    api.stream.mockResolvedValue({ ok: true, body: new ReadableStream({ start(controller) { controller.close() } }) })

    await state.handleSendMessage({ prompt: 'q' })

    expect(state.apiKeyStore.ensureSynced).toHaveBeenCalledTimes(1)
    expect(routerMock.push).not.toHaveBeenCalledWith('/settings')
    expect(api.stream).toHaveBeenCalledTimes(1)
  })

  it('挂载时把发送函数注册到离线队列（FESTATE-02）', () => {
    wrapper = mountHomeWorkspace()

    expect(offlineQueue.setSendCallback).toHaveBeenCalledWith(expect.any(Function))
  })

  it('登录成功后重置工作区并刷新历史（FRESCAN-54）', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.currentConversationId = '42'
    state.conversationHistory = [{ prompt: 'old' }]
    state.conversationHistoryMap.set('42', [{ prompt: 'old' }])
    const fetchHistory = vi.fn().mockResolvedValue()
    state.leftlistRef = { fetchHistory }

    await state.handleLogin()

    expect(fetchHistory).toHaveBeenCalledWith(true)
    expect(state.conversationHistory).toEqual([])
    expect(state.currentConversationId).toBeNull()
    expect(state.conversationHistoryMap.size).toBe(0)
  })

  it('登录成功后按 redirect 回到原访问页', async () => {
    routeMock.query = { redirect: '/settings?tab=unified' }
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.leftlistRef = { fetchHistory: vi.fn().mockResolvedValue() }

    await state.handleLogin()

    expect(routerMock.replace).toHaveBeenCalledWith('/settings?tab=unified')
  })

  it('忽略站外 redirect，避免开放重定向', async () => {
    routeMock.query = { redirect: '//evil.example.com' }
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.leftlistRef = { fetchHistory: vi.fn().mockResolvedValue() }

    await state.handleLogin()

    expect(routerMock.replace).not.toHaveBeenCalled()
  })

  it('登出后重置工作区并收起已打开工具（FRESCAN-54）', () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.currentConversationId = '42'
    state.conversationHistory = [{ prompt: 'old' }]
    state.conversationHistoryMap.set('42', [{ prompt: 'old' }])
    const hideAllTools = vi.spyOn(state.navigationStore, 'hideAllTools')

    state.handleLogout()

    expect(hideAllTools).toHaveBeenCalled()
    expect(state.conversationHistory).toEqual([])
    expect(state.conversationHistoryMap.size).toBe(0)
  })

  it('生成中按 Esc 中断流式请求，优先于关闭面板', async () => {
    wrapper = mountHomeWorkspace()
    await flushPromises()
    const state = wrapper.vm.$.setupState
    state.isStreamActive = true
    const abort = vi.spyOn(streamManager, 'abortCurrentRequest')
    const hideAllTools = vi.spyOn(state.navigationStore, 'hideAllTools')

    shortcutHandlers.get('escape')()

    expect(abort).toHaveBeenCalledTimes(1)
    expect(hideAllTools).not.toHaveBeenCalled()
  })

  it('未生成时按 Esc 保持原有行为：关闭工具面板', async () => {
    wrapper = mountHomeWorkspace()
    await flushPromises()
    const state = wrapper.vm.$.setupState
    state.isStreamActive = false
    const abort = vi.spyOn(streamManager, 'abortCurrentRequest')
    const hideAllTools = vi.spyOn(state.navigationStore, 'hideAllTools')

    shortcutHandlers.get('escape')()

    expect(abort).not.toHaveBeenCalled()
    expect(hideAllTools).toHaveBeenCalled()
  })

  it('新建会话时中断流式请求并清空草稿与侧栏高亮', () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.currentConversationId = '42'
    state.conversationHistory = [{ prompt: 'old' }]
    state.conversationHistoryMap.set('42', [{ prompt: 'old' }])
    state.isStreamActive = true
    const clearActiveHistory = vi.fn()
    const clearDraft = vi.fn()
    state.leftlistRef = { clearActiveHistory }
    state.bottominputRef = { clearDraft }
    const abort = vi.spyOn(streamManager, 'abortCurrentRequest')

    state.handleNewConversation()

    expect(abort).toHaveBeenCalled()
    expect(state.isStreamActive).toBe(false)
    expect(state.conversationHistory).toEqual([])
    expect(state.currentConversationId).toBeNull()
    expect(clearActiveHistory).toHaveBeenCalled()
    expect(clearDraft).toHaveBeenCalled()
  })

  it('移动端从抽屉新建会话后关闭抽屉，不在主区留下遮罩', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    await wrapper.get('.mobile-home-menu').trigger('click')
    expect(wrapper.find('.mobile-home-scrim').exists()).toBe(true)

    state.handleNewConversation()
    await flushPromises()

    expect(wrapper.find('.mobile-home-scrim').exists()).toBe(false)
    expect(wrapper.get('#leftlist').classes()).not.toContain('mobile-home-drawer-open')
  })

  it.each([undefined, 'chosen-model'])('传递联网模式并保持自动或显式选模：%s', async model => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
    vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(true)
    api.stream.mockResolvedValue({ ok: true, body: new ReadableStream({ start(controller) { controller.close() } }) })
    await state.handleSendMessage({ prompt: 'q', model, search_mode: 'on', search_depth: 'multi', use_reasoning: true })
    const [url, request] = api.stream.mock.calls.at(-1)
    expect(url).toBe('/chat')
    expect(request.search_mode).toBe('on')
    expect(request.search_depth).toBe('multi')
    expect(request.use_reasoning).toBe(true)
    expect(request.model).toBe(model)
    expect(state.conversationHistory[0].chatStage).toBe('')
  })

  it('请求被拒时展示后端可读文案，且错误只出现一次并保留重试', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
    vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(true)
    vi.spyOn(console, 'error').mockImplementation(() => {})
    api.stream.mockResolvedValue({
      ok: false,
      status: 400,
      json: async () => ({
        code: 'INPUT_VALIDATION_FAILED',
        message: '检测到疑似 XSS 攻击内容，请移除脚本标签、事件属性或 javascript: 协议后重试',
        details: { detected_issues: ['xss'] }
      })
    })

    await state.handleSendMessage({ prompt: '<script>alert(1)</script>' })

    const last = state.conversationHistory[state.conversationHistory.length - 1]
    expect(last.response).toBe('')
    expect(last.requestError.message).toContain('检测到疑似 XSS 攻击内容')
    expect(last.requestError.message).not.toContain('HTTP error! status')
    expect(last.retryRequest).toMatchObject({ prompt: '<script>alert(1)</script>' })
  })

  it('默认浅搜索，可切换多轮，关闭联网时禁用深度选择', async () => {
    wrapper = shallowMount(Bottominput, { global: {
      plugins: [createPinia()],
      stubs: { FileDropZone: { template: '<div />', methods: { setupDropZone() {}, cleanupDropZone() {} } } }
    } })
    expect(wrapper.text()).toContain('按需联网')
    expect(wrapper.find('select[aria-label="搜索深度"]').exists()).toBe(false)
    await wrapper.get('.config-toggle').trigger('click')
    const depth = wrapper.get('select[aria-label="搜索深度"]')
    expect(depth.element.value).toBe('shallow')
    await depth.setValue('multi')
    expect(wrapper.vm.$.setupState.searchDepth).toBe('multi')
    await wrapper.get('select[aria-label="联网模式"]').setValue('off')
    expect(depth.element.disabled).toBe(true)
    expect(wrapper.text()).toContain('联网关闭')
    await wrapper.get('select[aria-label="联网模式"]').setValue('on')
    expect(wrapper.text()).toContain('联网开启')
  })

  it('显示第二轮进度，并保留提前结束的说明', () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.currentConversationId = '1'
    state.conversationHistory = [{}]
    state.conversationHistoryMap.set('1', [{}])
    state.handleChatStream({ stage: 'searching', status: 'started', round: 2, total_rounds: 2 }, '1', 0, {})
    expect(state.conversationHistory[0].chatStage).toContain('第 2/2 轮')
    state.handleChatStream({ stage: 'searching', status: 'skipped', error: '缺少新文本' }, '1', 0, {})
    expect(state.conversationHistory[0].warnings).toEqual(['缺少新文本'])
  })

  it('流内错误写入错误卡片一次，且不把传输层占位串拼进正文', () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.currentConversationId = '1'
    state.conversationHistory = [{ prompt: 'q', response: '' }]
    state.conversationHistoryMap.set('1', [{ prompt: 'q', response: '' }])

    state.handleChatStream({ error: 'HTTP error! status: 400' }, '1', 0, { prompt: 'q' })

    const message = state.conversationHistory[0]
    expect(message.response).toBe('')
    expect(message.requestError).toBeTruthy()
    expect(message.requestError.message).not.toContain('HTTP error! status')
  })

  it('数字会话 id 与字符串缓存 key 能对上流式更新', () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {})
    state.currentConversationId = 1
    state.conversationHistory = [{ prompt: 'q', response: '' }]
    state.conversationHistoryMap.set('1', [{ prompt: 'q', response: '' }])
    state.handleChatStream({ stage: 'answering', status: 'started', model: 'm-1' }, 1, 0, { prompt: 'q' })
    expect(warn).not.toHaveBeenCalledWith('[WARN] Stream chat history not found:', 1)
    expect(state.conversationHistoryMap.get('1')[0].model).toBe('m-1')
    expect(state.conversationHistory[0].model).toBe('m-1')
    warn.mockRestore()
  })

  it('首轮收到 conversation_id 后仍能把流式增量写回迁移后的会话（FRESCAN-55）', () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.currentConversationId = 'temp_1'
    state.tempConversationId = 'temp_1'
    state.conversationHistory = [{ prompt: 'q', response: '', isStreaming: true }]
    state.conversationHistoryMap.set('temp_1', [{ prompt: 'q', response: '', isStreaming: true }])

    state.handleChatStream({ conversation_id: 42 }, 'temp_1', 0, { prompt: 'q' })
    expect(state.currentConversationId).toBe('42')
    expect(state.conversationHistoryMap.has('42')).toBe(true)
    expect(state.conversationHistoryMap.has('temp_1')).toBe(false)

    state.handleChatStream(
      { choices: [{ delta: { content: '迁移后的回复' } }] },
      'temp_1',
      0,
      { prompt: 'q' }
    )
    state.streamUpdateBatcher.flush()

    expect(state.conversationHistoryMap.get('42')[0].response).toBe('迁移后的回复')
    expect(state.conversationHistory[0].response).toBe('迁移后的回复')
  })

  it('从历史接口恢复来源和失败提示', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(api, 'post').mockResolvedValue({ ok: true, json: async () => ({ items: [{
      id: 1, conversation_id: 21, prompt: 'q', response: 'a', metadata: {
         sources: [{ kind: 'file', title: 'report.txt' }],
         warnings: [{ stage: 'searching', error: '搜索失败' }], model: 'model-a', search_depth: 'multi',
         usage: { prompt_tokens: 10, completion_tokens: 4, total_tokens: 14 },
         tool_calls: [{ id: 'call-1', name: 'search', arguments: '{"q":"test"}' }]
      }
    }] }) })
    await state.handleSelectHistory({ conversation_id: 21 })
    expect(state.conversationHistory[0].sources[0].title).toBe('report.txt')
    expect(state.conversationHistory[0].warnings).toEqual(['搜索失败'])
    expect(state.conversationHistory[0].model).toBe('model-a')
    expect(state.conversationHistory[0].searchDepth).toBe('multi')
    expect(state.conversationHistory[0].usage.total_tokens).toBe(14)
    expect(state.conversationHistory[0].toolCalls[0].name).toBe('search')
  })

  it('规范化分页历史并同步会话缓存', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.currentConversationId = 21
    state.conversationHistory = [{ id: 2, prompt: 'newer', response: 'new' }]
    state.conversationHistoryMap.set('21', state.conversationHistory)

    state.handlePrependHistory([{
      id: 1,
      conversation_id: 21,
      prompt: 'older',
      response: 'old',
      thinking: 'reasoning',
      metadata: { usage: { total_tokens: 3 }, tool_calls: [{ name: 'lookup' }] }
    }])

    expect(state.conversationHistory[0].reasoning).toBe('reasoning')
    expect(state.conversationHistory[0].usage.total_tokens).toBe(3)
    expect(state.conversationHistoryMap.get('21')[0].toolCalls[0].name).toBe('lookup')
  })

  it('通过遮罩和 Escape 关闭抽屉并恢复触发按钮焦点', async () => {
    wrapper = mountHomeWorkspace()
    const trigger = wrapper.get('.mobile-home-menu')

    await trigger.trigger('click')
    expect(wrapper.get('#leftlist').classes()).toContain('mobile-home-drawer-open')
    expect(wrapper.get('#leftlist').attributes('role')).toBe('dialog')
    expect(wrapper.get('#leftlist').attributes('aria-modal')).toBe('true')

    await wrapper.get('.mobile-home-scrim').trigger('click')
    expect(wrapper.find('.mobile-home-scrim').exists()).toBe(false)
    expect(document.activeElement).toBe(trigger.element)

    await trigger.trigger('click')
    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }))
    await wrapper.vm.$nextTick()
    expect(wrapper.find('.mobile-home-scrim').exists()).toBe(false)
    expect(document.activeElement).toBe(trigger.element)
  })

  it('恢复会话时保留正在搜索的本地消息，不向历史接口覆盖', async () => {
    localStorage.setItem('chatState', JSON.stringify({
      currentConversationId: '21',
      conversationHistory: [{ prompt: '就业数据', response: '', isStreaming: true, chatStage: '正在搜索资料' }],
      selectedHistoryItem: { conversation_id: 21 },
      timestamp: Date.now()
    }))
    wrapper = mountHomeWorkspace()
    await flushPromises()
    const state = wrapper.vm.$.setupState
    expect(state.conversationHistory[0].chatStage).toBe('正在搜索资料')
    expect(state.conversationHistory[0].isStreaming).toBe(true)
    expect(api.post).not.toHaveBeenCalled()
  })

  it('刷新后在搜索或回答阶段自动续请同一条消息', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
    vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(true)
    api.stream.mockImplementation(() => new Promise(() => {}))

    state.currentConversationId = 'temp_1'
    state.conversationHistory = [{ prompt: '就业数据', response: '部分回答', isStreaming: true, chatStage: '正在生成回答' }]
    state.conversationHistoryMap.set('temp_1', state.conversationHistory)
    streamManager.saveStreamRequestState(
      { prompt: '就业数据', stream: true, search_mode: 'on', search_depth: 'shallow' },
      { prompt: '就业数据', search_mode: 'on', search_depth: 'shallow' },
      'temp_1'
    )

    const resumePromise = state.restoreStream()
    await flushPromises()

    expect(api.stream).toHaveBeenCalledWith(
      '/chat',
      expect.objectContaining({ prompt: '就业数据', search_mode: 'on', search_depth: 'shallow' }),
      expect.anything()
    )
    expect(state.conversationHistory).toHaveLength(1)
    expect(state.conversationHistory[0].isStreaming).toBe(true)
    expect(state.conversationHistory[0].chatStage).toBe('正在生成回答')
    resumePromise.catch(() => {})
  })

  it('刷新前保留流式请求状态和搜索阶段', async () => {
    wrapper = mountHomeWorkspace()
    await flushPromises()
    const state = wrapper.vm.$.setupState
    state.currentConversationId = 'temp_1'
    state.conversationHistory = [{ prompt: 'q', isStreaming: true, chatStage: '正在搜索资料' }]
    streamManager.saveStreamRequestState({ prompt: 'q', stream: true }, { prompt: 'q' }, 'temp_1')

    window.dispatchEvent(new Event('beforeunload'))

    expect(JSON.parse(localStorage.getItem('streamRequestState')).isStreaming).toBe(true)
    expect(JSON.parse(localStorage.getItem('chatState')).conversationHistory[0].chatStage).toBe('正在搜索资料')
  })

  describe('用户主动停止生成', () => {
    async function abortWhileStreaming(messageData = {}, { conversationId = '' } = {}) {
      wrapper = mountHomeWorkspace()
      const state = wrapper.vm.$.setupState
      vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
      vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(true)
      state.currentConversationId = conversationId

      api.stream.mockImplementation((url, data, signal) => {
        return new Promise((resolve, reject) => {
          signal.addEventListener('abort', () => {
            reject(new DOMException('Aborted', 'AbortError'))
          })
        })
      })

      const sendPromise = state.handleSendMessage({ prompt: '写点东西', ...messageData })
      await flushPromises()
      streamManager.abortCurrentRequest()
      await sendPromise
      return state
    }

    it('中断不计入错误日志，普通聊天提示改为已停止生成', async () => {
      const consoleError = vi.spyOn(console, 'error').mockImplementation(() => {})
      const state = await abortWhileStreaming()

      expect(consoleError).not.toHaveBeenCalledWith('发送消息失败:', expect.anything())
      const last = state.conversationHistory[state.conversationHistory.length - 1]
      expect(last.isStreaming).toBe(false)
      expect(last.response).toContain('已暂停：已停止生成')
      expect(last.response).not.toContain('项目生成已停止')
      consoleError.mockRestore()
    })

    it('项目生成场景保留原有暂停文案', async () => {
      const consoleError = vi.spyOn(console, 'error').mockImplementation(() => {})
      const state = await abortWhileStreaming(
        { is_project_generator: true, model: 'deepseek-chat', session_id: 'session-1' },
        { conversationId: 'project-conv-1' }
      )

      const last = state.conversationHistory[state.conversationHistory.length - 1]
      expect(last.response).toContain('已暂停：项目生成已停止')
      consoleError.mockRestore()
    })
  })
})
