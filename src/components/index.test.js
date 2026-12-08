import { createPinia, setActivePinia } from 'pinia'
import { flushPromises, shallowMount } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const offlineQueue = vi.hoisted(() => ({
  isOnline: { value: true },
  queueMessage: vi.fn(),
  setSendCallback: vi.fn()
}))

vi.mock('@/composables/useKeyboardShortcuts', () => ({
  useKeyboardShortcuts: () => ({ register: () => () => {} })
}))
vi.mock('@/composables/useOfflineQueue', () => ({
  useOfflineQueue: () => offlineQueue
}))
vi.mock('@/utils/api/index', () => ({ api: { post: vi.fn(), stream: vi.fn() } }))

import HomeWorkspace from './index.vue'
import Bottominput from './bottominput.vue'
import { api } from '@/utils/api/index'
import { rememberLoginRedirect } from '@/utils/loginRedirect'
import { streamManager } from '@/utils/streamManager'

let wrapper

const LeftlistStub = {
  inheritAttrs: false,
  template: '<aside id="leftlist" v-bind="$attrs"><button type="button">新建会话</button></aside>'
}

const routerPush = vi.hoisted(() => vi.fn())
const routeState = vi.hoisted(() => ({ path: '/', query: {} }))
const routerReplace = vi.hoisted(() => vi.fn())
vi.mock('vue-router', () => ({
  useRouter: () => ({ push: routerPush, replace: routerReplace }),
  useRoute: () => routeState
}))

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
    sessionStorage.clear()
    setActivePinia(createPinia())
    api.post.mockClear()
    api.stream.mockClear()
    routerPush.mockClear()
    routerReplace.mockClear()
    routeState.path = '/'
    routeState.query = {}
    offlineQueue.isOnline.value = true
    offlineQueue.queueMessage.mockClear()
    offlineQueue.setSendCallback.mockClear()
  })

  afterEach(() => {
    wrapper?.unmount()
    wrapper = null
    vi.restoreAllMocks()
  })

  it('提供主工作区、输入区和移动导航入口', () => {
    wrapper = mountHomeWorkspace()

    expect(wrapper.get('.main-content').attributes('role')).toBe('main')
    expect(wrapper.get('.main-content').attributes('id')).toBe('main-content')
    expect(wrapper.get('.main-content').attributes('tabindex')).toBe('-1')
    expect(wrapper.get('.bottom-wrapper').attributes('aria-label')).toBe('消息输入区')
    expect(wrapper.get('.mobile-home-menu').attributes('aria-label')).toBe('打开主导航')
    expect(wrapper.get('.mobile-home-login').text()).toBe('登录')
    expect(wrapper.get('#leftlist').classes()).not.toContain('mobile-home-drawer-open')
    expect(wrapper.findComponent({ name: 'MessageEditor' }).exists()).toBe(false)
    expect(wrapper.findComponent({ name: 'KeyboardShortcutsHelp' }).exists()).toBe(false)
  })

  it('移动端登录入口直接弹出登录框', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    const openLogin = vi.fn()
    state.leftlistRef = { openLogin }

    state.openMobileLogin()

    expect(openLogin).toHaveBeenCalledTimes(1)
    expect(state.homeDrawerOpen).toBe(false)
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

  it('编辑消息不再把原文同步到底部输入框', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState

    state.handleEditMessage({ prompt: '缓存雪崩是什么？一句话。' })
    await flushPromises()

    const bottominput = wrapper.findComponent(Bottominput)
    expect(Object.keys(bottominput.props()).sort()).toEqual(['isStreaming', 'validateSend'])
    expect(bottominput.attributes('edit-message')).toBeUndefined()
    expect(state.editMessage).toBe('缓存雪崩是什么？一句话。')
  })

  it('队列重发时 Key 已失效则抛错保留消息', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(false)
    state.apiKeyStore.ensureKeysLoaded = vi.fn().mockResolvedValue(false)
    const send = vi.spyOn(state, 'handleSendMessage')

    const replay = offlineQueue.setSendCallback.mock.calls.at(-1)[0]
    await expect(replay({ prompt: '排队消息' })).rejects.toThrow('未配置 API Key/接口密钥')
    expect(send).not.toHaveBeenCalled()
  })

  it('未配置 Key 时保留草稿、显示常驻提示并引导前往设置', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
    vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(false)
    state.apiKeyStore.ensureKeysLoaded = vi.fn().mockResolvedValue(false)

    const accepted = await state.validateSend({ prompt: '保留这条草稿' })

    expect(accepted).toBe(false)
    expect(state.keySetupRequired).toBe(true)
    await flushPromises()
    expect(wrapper.find('.key-setup-notice').exists()).toBe(true)
    expect(wrapper.text()).toContain('消息已保留')

    await wrapper.get('.key-setup-action').trigger('click')
    expect(routerPush).toHaveBeenCalledWith('/settings')
    expect(state.keySetupRequired).toBe(false)
  })

  it('配置 Key 后自动收起未配置提示', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.keySetupRequired = true
    await flushPromises()
    expect(wrapper.find('.key-setup-notice').exists()).toBe(true)

    state.apiKeyStore.tokens.push({
      id: 1,
      provider: 'siliconflow',
      token: 'sk-test',
      enabled: true,
      expires_at: new Date(Date.now() + 3600_000).toISOString()
    })
    await flushPromises()

    expect(state.keySetupRequired).toBe(false)
    expect(wrapper.find('.key-setup-notice').exists()).toBe(false)
  })

  it('回答气泡的重新生成会复用原问题并跳过输入框', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
    vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(true)
    api.stream.mockResolvedValue({ ok: true, body: new ReadableStream({ start(controller) { controller.close() } }) })

    state.handleRegenerateMessage({ prompt: '解释闭包', model: 'demo-model', searchDepth: 'multi' })
    await flushPromises()

    const [, request] = api.stream.mock.calls.at(-1)
    expect(request.prompt).toBe('解释闭包')
    expect(request.model).toBe('demo-model')
    expect(request.search_depth).toBe('multi')
    expect(wrapper.findComponent(Bottominput).emitted('send')).toBeUndefined()
  })

  it('流式生成时不会重复触发重新生成', () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.isLoading = true
    const send = vi.spyOn(state, 'handleSendMessage')

    state.handleRegenerateMessage({ prompt: '解释闭包' })

    expect(send).not.toHaveBeenCalled()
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
    state.homeDrawerOpen = true
    const fetchHistory = vi.fn().mockResolvedValue()
    state.leftlistRef = { fetchHistory }

    await state.handleLogin()

    expect(fetchHistory).toHaveBeenCalledWith(true)
    expect(state.homeDrawerOpen).toBe(false)
    expect(state.conversationHistory).toEqual([])
    expect(state.currentConversationId).toBeNull()
    expect(state.conversationHistoryMap.size).toBe(0)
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

  it('附件全部缺少可用标识时拦截发送，不发起流式请求', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
    vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(true)
    api.stream.mockResolvedValue({ ok: true, body: new ReadableStream({ start(controller) { controller.close() } }) })

    await state.handleSendMessage({
      prompt: '带失败附件',
      files: [{ name: 'broken.pdf', category: 'document', fileId: null, id: null }]
    })

    expect(api.stream).not.toHaveBeenCalled()
    expect(state.isLoading).toBe(false)
  })

  it('聊天里明确要求画图时跳转绘画页并预填提示词', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
    vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(true)

    await state.handleSendMessage({ prompt: '帮我画一幅雪山日出' })

    expect(api.stream).not.toHaveBeenCalled()
    expect(routerPush).toHaveBeenCalledWith('/image-generate')
    expect(JSON.parse(sessionStorage.getItem('image-generate-session-v1')).prompt).toBe('雪山日出')
  })

  it('通过工具直达链接打开对应工具并保留 query 便于关闭时清理', async () => {
    routeState.query = { tool: 'dockerConfig' }
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    await state.openToolFromQuery()

    expect(routerReplace).not.toHaveBeenCalled()
    expect(state.pendingTool).toBe('dockerConfig')
  })

  it('关闭工具面板后清理直达链接 query', async () => {
    routeState.query = { tool: 'dockerConfig' }
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState

    await state.closeTool('dockerConfig')

    expect(routerReplace).toHaveBeenCalledWith({ path: '/', query: {} })
  })

  it('登录成功后打开直达链接待处理的工具', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    const fetchHistory = vi.fn().mockResolvedValue()
    state.leftlistRef = { fetchHistory }
    state.pendingTool = 'taskQueue'

    await state.handleLogin()

    expect(state.navigationStore.showTaskQueue).toBe(true)
    expect(state.pendingTool).toBeNull()
  })

  it('受保护页面跳回首页时提示登录，并在登录后返回目标页', async () => {
    routeState.query = { login_required: '1', redirect: '/settings' }
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    await flushPromises()

    expect(routerReplace).toHaveBeenCalledWith({ path: '/', query: { redirect: '/settings' } })

    state.leftlistRef = { fetchHistory: vi.fn().mockResolvedValue() }
    await state.handleLogin()

    expect(routerPush).toHaveBeenCalledWith('/settings')
  })

  it('登录成功后回跳到会话中记住的受保护页面', async () => {
    rememberLoginRedirect('/chart-editor')
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    state.leftlistRef = { fetchHistory: vi.fn().mockResolvedValue() }

    await state.handleLogin()

    expect(routerPush).toHaveBeenCalledWith('/chart-editor')
  })

  it('绘画相关提问仍按普通消息发送', async () => {
    wrapper = mountHomeWorkspace()
    const state = wrapper.vm.$.setupState
    vi.spyOn(state.userStore, 'isLoggedIn', 'get').mockReturnValue(true)
    vi.spyOn(state.apiKeyStore, 'hasSiliconflowKey', 'get').mockReturnValue(true)
    api.stream.mockResolvedValue({ ok: true, body: new ReadableStream({ start(controller) { controller.close() } }) })

    await state.handleSendMessage({ prompt: '如何生成图片？' })

    expect(routerPush).not.toHaveBeenCalled()
    expect(api.stream).toHaveBeenCalledWith('/chat', expect.objectContaining({ prompt: '如何生成图片？' }), expect.anything())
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
})
