  <template>
    <div class="main-layout">
      <div class="mobile-home-toolbar">
        <span class="mobile-home-title">CodingMatrix</span>
        <button
          v-if="!userStore.isLoggedIn"
          class="mobile-home-login"
          type="button"
          @click="openMobileLogin"
        >
          登录
        </button>
        <button
          ref="homeMenuTrigger"
          class="mobile-home-menu"
          type="button"
          aria-label="打开主导航"
          @click="openHomeDrawer"
        >
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="18" height="18" aria-hidden="true">
            <line x1="4" y1="6" x2="20" y2="6" />
            <line x1="4" y1="12" x2="20" y2="12" />
            <line x1="4" y1="18" x2="20" y2="18" />
          </svg>
          <span>导航</span>
        </button>
      </div>

      <ErrorBoundary component-name="左侧边栏">
        <Leftlist
          ref="leftlistRef"
          :class="{ 'sidebar-visible': true, 'mobile-home-drawer-open': homeDrawerOpen }"
          aria-label="主导航"
          :role="homeDrawerOpen ? 'dialog' : undefined"
          :aria-modal="homeDrawerOpen ? 'true' : undefined"
          :tabindex="homeDrawerOpen ? -1 : undefined"
          @select-history="handleSelectHistory"
          @delete-history="handleDeleteHistory"
          @new-conversation="handleNewConversation"
          @use-tool="handleUseTool"
          @login="handleLogin"
          @logout="handleLogout"
          @close-search="closeTool('searchHistory')"
        />
      </ErrorBoundary>

      <button
        v-if="homeDrawerOpen"
        class="mobile-home-scrim"
        type="button"
        aria-label="关闭主导航"
        @click="closeHomeDrawer"
      ></button>

      <!-- 主内容区 -->
      <main id="main-content" class="main-content" role="main" tabindex="-1">
        <ErrorBoundary component-name="对话内容">
          <CenterContent
            ref="centerContentRef"
            :conversation-history="conversationHistory"
            :history-item="selectedHistoryItem"
            :conversation-id="currentConversationId"
            :has-more-history="false"
            :is-loading="isHistoryLoading"
            aria-label="对话内容区"
            @load-more-history="handleLoadMoreHistory"
            @prepend-history="handlePrependHistory"
            @quick-prompt="handleQuickPrompt"
            @edit-message="handleEditMessage"
            @retry-message="handleSendMessage"
            @regenerate-message="handleRegenerateMessage"
          />
        </ErrorBoundary>
      <!-- 底部输入区 -->
      <div class="bottom-wrapper" role="form" aria-label="消息输入区">
        <div v-if="keySetupRequired" class="key-setup-notice" role="alert">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true">
            <circle cx="12" cy="12" r="9" />
            <line x1="12" y1="8" x2="12" y2="13" />
            <line x1="12" y1="16" x2="12.01" y2="16" />
          </svg>
          <div class="key-setup-copy">
            <strong>未配置 API Key/接口密钥</strong>
            <span>消息已保留。配置完成后即可继续发送。</span>
          </div>
          <button type="button" class="key-setup-action" @click="goToSettings">前往设置</button>
        </div>
        <Bottominput
          ref="bottominputRef"
          :is-streaming="isStreamActive"
          :validate-send="validateSend"
          @send="handleSendMessage"
          @stop="abortStream"
          @require-login="handleRequireLogin"
        />
      </div>
      </main>

      <!-- Toast 通知 -->
      <ToastContainer />

      <!-- 消息编辑器 -->
      <MessageEditor
        v-if="showMessageEditor"
        :message="editMessage"
        :visible="showMessageEditor"
        @save="handleSaveEdit"
        @cancel="handleCancelEdit"
      />

      <!-- 工具组件们 -->
      <NginxConfig
        v-if="showNginxConfig"
        ref="nginxConfigRef"
        :visible="showNginxConfig"
        @close="closeTool('nginxConfig')"
      />

      <Dockerfile
        v-if="showDockerConfig"
        :visible="showDockerConfig"
        @close="closeTool('dockerConfig')"
      />

      <VirtualGirl
        v-if="showVirtualGirl"
        ref="virtualGirlRef"
        :visible="showVirtualGirl"
        @close="closeTool('virtualGirl')"
        @update:visible="val => { if (!val) closeTool('virtualGirl') }"
      />

      <TaskQueue
        v-if="showTaskQueue"
        :visible="showTaskQueue"
        @close="closeTool('taskQueue')"
      />

      <!-- 快捷键帮助弹窗 -->
      <KeyboardShortcutsHelp
        v-if="showShortcutsHelp"
        :visible="showShortcutsHelp"
        @close="showShortcutsHelp = false"
      />
    </div>
  </template>

<script setup>
  import { ref, onMounted, onUnmounted, watch, nextTick, computed, defineAsyncComponent } from 'vue'
  import { useRoute, useRouter } from 'vue-router'
  import Bottominput from './bottominput.vue'
  import CenterContent from './centerContent.vue'
  import Leftlist from './leftlist.vue'
  import ErrorBoundary from './ErrorBoundary.vue'
  import { api } from '@/utils/api/index'
  import { streamManager } from '@/utils/streamManager'
  import { consumeJsonStream } from '@/utils/streamParser'
  import { createStreamUpdateBatcher } from '@/utils/streamUpdateBatcher'
  import { useNavigationStore } from '@/stores/navigation'
  import { useUserStore } from '@/stores/user'
  import { useApiKeyStore } from '@/stores/apikey'
  import { useToast } from '@/composables/useToast'
  import { useOfflineQueue } from '@/composables/useOfflineQueue'
  import { useKeyboardShortcuts } from '@/composables/useKeyboardShortcuts'
  import { normalizeRequestError, getRequestErrorMessage } from '@/utils/requestError'
  import { extractImagePrompt, stageImageGeneration } from '@/utils/imageIntent'
  import { toolFromQuery } from '@/utils/toolRoutes'
  import { consumeLoginRedirect, normalizeLoginRedirect } from '@/utils/loginRedirect'
  import { normalizeServerTimestamp } from '@/utils/time'

  // 工具组件延迟加载 - 减少初始包大小
  const NginxConfig = defineAsyncComponent(() => import('./NginxConfig.vue'))
  const Dockerfile = defineAsyncComponent(() => import('./Dockerfile.vue'))
  const VirtualGirl = defineAsyncComponent(() => import('./VirtualGirl.vue'))
  const TaskQueue = defineAsyncComponent(() => import('./TaskQueue.vue'))
  const MessageEditor = defineAsyncComponent(() => import('./MessageEditor.vue'))
  const KeyboardShortcutsHelp = defineAsyncComponent(() => import('./KeyboardShortcutsHelp.vue'))

  const apiUrl = import.meta.env.VITE_API_BASE || '/api/v1'

  const navigationStore = useNavigationStore()
  const userStore = useUserStore()
  const apiKeyStore = useApiKeyStore()
  const router = useRouter()
  const route = useRoute()
  const { error: showError, success: showSuccess } = useToast()
  const offlineQueue = useOfflineQueue()
  const { register } = useKeyboardShortcuts()

  const bottominputRef = ref(null)
  const showShortcutsHelp = ref(false)
  const homeDrawerOpen = ref(false)
  const homeMenuTrigger = ref(null)

  // 消息编辑状态
  const editMessage = ref('')
  const showMessageEditor = ref(false)
  const pendingTool = ref(null)
  const loginRedirectTarget = computed(() => {
    return normalizeLoginRedirect(route.query?.redirect)
  })

  const leftlistRef = ref(null)
  const centerContentRef = ref(null)
  const virtualGirlRef = ref(null)
  const nginxConfigRef = ref(null)
  const selectedHistoryItem = ref(null)
  const conversationHistory = ref([])
  const currentConversationId = ref(null)
  const tempConversationId = ref(null)
  const conversationHistoryMap = ref(new Map())
  const isLoading = ref(false)
  const isHistoryLoading = ref(false)
  const isStreamActive = ref(false)
  let pageUnloading = false

  const showNginxConfig = computed(() => navigationStore.showNginxConfig)
  const showDockerConfig = computed(() => navigationStore.showDockerConfig)
  const showVirtualGirl = computed(() => navigationStore.showVirtualGirl)
  const showTaskQueue = computed(() => navigationStore.showTaskQueue)

  const MAX_CONVERSATION_CACHE = 50

  const openHomeDrawer = async () => {
    homeDrawerOpen.value = true
    await nextTick()
    leftlistRef.value?.$el?.focus()
  }

  const openMobileLogin = () => {
    leftlistRef.value?.openLogin?.()
  }

  const closeHomeDrawer = async () => {
    homeDrawerOpen.value = false
    await nextTick()
    homeMenuTrigger.value?.focus()
  }

  const handleHomeDrawerKeydown = event => {
    if (!homeDrawerOpen.value) return
    if (event.key === 'Escape') {
      closeHomeDrawer()
      return
    }
    if (event.key !== 'Tab') return

    const drawer = leftlistRef.value?.$el
    const focusable = [...(drawer?.querySelectorAll(
      'button:not([disabled]), [href], input:not([disabled]), [tabindex]:not([tabindex="-1"])'
    ) || [])]
    if (focusable.length === 0) {
      event.preventDefault()
      drawer?.focus()
      return
    }

    const first = focusable[0]
    const last = focusable[focusable.length - 1]
    if (event.shiftKey && (document.activeElement === first || document.activeElement === drawer)) {
      event.preventDefault()
      last.focus()
    } else if (!event.shiftKey && document.activeElement === last) {
      event.preventDefault()
      first.focus()
    }
  }

  const conversationKey = conversationId => {
    if (conversationId === null || conversationId === undefined || conversationId === '') return ''
    return String(conversationId)
  }

  // 首轮消息拿到后端 conversation_id 后，缓存会从 temp_* 迁移到真实 ID。
  // 流式回调手里的旧 key 随之失效，需要回落到当前会话，否则增量与收尾都会丢。
  const resolveStreamKey = streamConversationId => {
    const key = conversationKey(streamConversationId)
    if (conversationHistoryMap.value.has(key)) return key
    return conversationKey(currentConversationId.value)
  }

  const saveConversationToMap = (conversationId, customHistory = null) => {
    if (conversationId) {
      const key = conversationKey(conversationId)
      const historyToSave = customHistory !== null ? customHistory : conversationHistory.value
      conversationHistoryMap.value.set(key, JSON.parse(JSON.stringify(historyToSave)))

      // LRU 清理：超出上限时淘汰最早的条目
      if (conversationHistoryMap.value.size > MAX_CONVERSATION_CACHE) {
        const evictCount = conversationHistoryMap.value.size - MAX_CONVERSATION_CACHE
        const keys = conversationHistoryMap.value.keys()
        for (let i = 0; i < evictCount; i++) {
          conversationHistoryMap.value.delete(keys.next().value)
        }
      }
    }
  }

  const streamUpdateBatcher = createStreamUpdateBatcher(update => {
    const updateKey = resolveStreamKey(update.conversationId)
    const history = conversationHistoryMap.value.get(updateKey)
    const message = history?.[update.lastIndex]
    if (!message) return

    message.response = (message.response || '') + update.responseDelta
    message.reasoning = (message.reasoning || '') + update.reasoningDelta

    if (String(currentConversationId.value) === updateKey) {
      const visibleMessage = conversationHistory.value[update.lastIndex]
      if (visibleMessage) {
        Object.assign(visibleMessage, {
          response: message.response,
          reasoning: message.reasoning
        })
      }
    }
  })

  const getConversationFromMap = conversationId => {
    if (conversationId) {
      const key = conversationKey(conversationId)
      const cached = conversationHistoryMap.value.get(key)
      if (cached) {
        return JSON.parse(JSON.stringify(cached))
      }
    }
    return null
  }

  const SESSION_RESTORE_MAX_AGE = 24 * 60 * 60 * 1000

  const normalizeHistoryMessage = message => {
    const metadata = message.metadata || {}
    const warnings = (metadata.warnings || []).map(warning => (
      typeof warning === 'string'
        ? warning
        : warning.error || warning.message || warning.stage || JSON.stringify(warning)
    ))

    return {
      id: message.id,
      conversation_id: parseInt(message.conversation_id, 10),
      prompt: message.prompt,
      response: message.response || '',
      reasoning: message.thinking || '',
      thinkingOpen: true,
      createdAt: normalizeServerTimestamp(message.created_at),
      title: message.title,
      sources: metadata.sources || [],
      model: metadata.model || message.model || '',
      searchDepth: metadata.search_depth || 'shallow',
      warnings,
      usage: metadata.usage || message.usage,
      toolCalls: metadata.tool_calls || message.tool_calls || []
    }
  }

  const saveStateToStorage = () => {
    const state = {
      selectedHistoryItem: selectedHistoryItem.value,
      conversationHistory: conversationHistory.value,
      currentConversationId: currentConversationId.value,
      timestamp: Date.now()
    }
    localStorage.setItem('chatState', JSON.stringify(state))
  }

  const restoreStateFromStorage = async () => {
    try {
      const savedState = localStorage.getItem('chatState')
      if (!savedState) return false

      const state = JSON.parse(savedState)
      if (Date.now() - state.timestamp > SESSION_RESTORE_MAX_AGE) {
        localStorage.removeItem('chatState')
        return false
      }

      const conversationId = state.currentConversationId
      if (!conversationId) return false

      const localHistory = state.conversationHistory || []
      const hasLiveStream = localHistory.some(message => message.isStreaming)
        || Boolean(streamManager.getStreamRequestState()?.isStreaming)

      if (hasLiveStream && localHistory.length) {
        currentConversationId.value = conversationId
        conversationHistory.value = localHistory
        selectedHistoryItem.value = state.selectedHistoryItem
        if (String(conversationId).startsWith('temp_')) {
          tempConversationId.value = conversationId
        }
        saveConversationToMap(conversationId)
        return true
      }

      if (String(conversationId).startsWith('temp_')) {
        currentConversationId.value = conversationId
        conversationHistory.value = localHistory
        selectedHistoryItem.value = state.selectedHistoryItem
        tempConversationId.value = conversationId
        saveConversationToMap(conversationId)
        return true
      }

      const cachedHistory = getConversationFromMap(conversationId)
      if (cachedHistory) {
        currentConversationId.value = conversationId
        conversationHistory.value = cachedHistory
        selectedHistoryItem.value = state.selectedHistoryItem
        return true
      }

      try {
        isHistoryLoading.value = true
        const convId = parseInt(conversationId, 10)
        if (isNaN(convId) || convId <= 0) {
          conversationHistory.value = []
          isHistoryLoading.value = false
          return false
        }
        const response = await api.post('/conversation/history', {
          conversation_id: convId,
          last_history_id: null,
          limit: 50
        })

        if (response.ok) {
          const data = await response.json()
          if (data.items && data.items.length > 0) {
            const historyItems = data.items.map(normalizeHistoryMessage)
            currentConversationId.value = conversationId
            conversationHistory.value = historyItems
            selectedHistoryItem.value = state.selectedHistoryItem
            saveConversationToMap(conversationId)
            return true
          }
        }
      } catch (e) {
        console.error('恢复会话历史失败:', e)
      } finally {
        isHistoryLoading.value = false
      }

      localStorage.removeItem('chatState')
      return false
    } catch (error) {
      console.error('[ERR] Restore state failed:', error)
      localStorage.removeItem('chatState')
      return false
    }
  }

  let _saveStateTimer = null
  const debouncedSaveState = () => {
    clearTimeout(_saveStateTimer)
    _saveStateTimer = setTimeout(() => saveStateToStorage(), 1000)
  }

  watch(
    [selectedHistoryItem, conversationHistory, currentConversationId],
    () => {
      debouncedSaveState()
    },
    { deep: true }
  )

  const handleRequireLogin = () => {
    if (leftlistRef.value?.openLogin) {
      leftlistRef.value.openLogin()
    }
  }

  const promptLoginRequired = async () => {
    if (route.query?.login_required !== '1') return
    showError('请先登录后再访问该页面', 5000)
    await nextTick()
    handleRequireLogin()

    // 移除一次性提示标记，保留 redirect 以便登录成功后回到原页面。
    const rest = Object.fromEntries(
      Object.entries(route.query).filter(([key]) => key !== 'login_required')
    )
    router.replace({ path: route.path, query: rest })
  }

  const handleEditMessage = message => {
    editMessage.value = message.prompt
    showMessageEditor.value = true
  }

  const handleSaveEdit = data => {
    const newMessage = typeof data === 'string' ? data : data.newMessage
    const messageData = {
      prompt: newMessage,
      use_reasoning: typeof data === 'object' ? data.use_reasoning : false
    }

    editMessage.value = ''
    showMessageEditor.value = false

    if (!isLoading.value) {
      handleSendMessage(messageData)
    }
  }

  const handleCancelEdit = () => {
    editMessage.value = ''
    showMessageEditor.value = false
  }

  const handleRegenerateMessage = message => {
    if (isLoading.value || !message?.prompt) return
    handleSendMessage({
      prompt: message.prompt,
      model: message.model,
      use_reasoning: message.useReasoning ?? message.use_reasoning ?? false,
      search_mode: message.searchMode ?? message.search_mode,
      search_depth: message.searchDepth ?? message.search_depth
    })
  }

  const handleUseTool = async toolName => {
    openWorkspaceTool(toolName)
    if (toolFromQuery(route.query) !== toolName) {
      await router.replace({
        path: route.path,
        query: { ...route.query, tool: toolName }
      })
    }
  }

  const closeTool = toolName => {
    navigationStore.hideTool(toolName)
    if (toolFromQuery(route.query) === toolName) {
      const rest = Object.fromEntries(
        Object.entries(route.query).filter(([key]) => key !== 'tool')
      )
      router.replace({ path: route.path, query: rest })
    }
  }

  const openToolFromQuery = async () => {
    const tool = toolFromQuery(route.query)
    if (!tool) return
    // 直达链接可能在应用恢复登录态之前挂载，等待一次恢复再决定直接打开还是暂存到登录后。
    await userStore.restoreUser()
    if (userStore.isLoggedIn) {
      openWorkspaceTool(tool)
    } else {
      // 未登录访问直达链接时先记住工具，登录成功后再打开
      pendingTool.value = tool
    }
  }

  const openWorkspaceTool = tool => {
    if (tool === 'searchHistory') {
      leftlistRef.value?.openSearch?.()
      return
    }
    navigationStore.showTool(tool)
  }

  watch(
    () => toolFromQuery(route.query),
    tool => {
      if (tool) {
        openToolFromQuery()
      } else {
        navigationStore.hideAllTools()
      }
    }
  )

  // 发送前校验：未配置 Key 时保留用户草稿，明确提示并留在当前页
  const keySetupRequired = ref(false)

  const goToSettings = () => {
    keySetupRequired.value = false
    router.push('/settings')
  }

  // 配置成功后自动收起提示，无需用户手动关闭
  watch(
    () => apiKeyStore.hasSiliconflowKey,
    configured => {
      if (configured) keySetupRequired.value = false
    }
  )

  const validateSend = async messageData => {
    if (messageData.model) return true
    if (!apiKeyStore.hasSiliconflowKey) {
      await apiKeyStore.ensureKeysLoaded?.()
    }
    if (apiKeyStore.hasSiliconflowKey) return true
    keySetupRequired.value = true
    showError('未配置 API Key/接口密钥，消息已保留。请到「设置」完成配置后再发送', 6000)
    return false
  }

  const handleQuickPrompt = prompt => {
    handleSendMessage({
      prompt,
      model: undefined,
      use_reasoning: false
    })
  }

  const createRetryRequest = messageData => {
    const retryRequest = {
      prompt: messageData.prompt,
      model: messageData.model,
      stream: messageData.stream,
      use_reasoning: messageData.use_reasoning,
      search_mode: messageData.search_mode,
      search_depth: messageData.search_depth,
      conversation_id: messageData.conversation_id,
      files: messageData.files,
      is_project_generator: messageData.is_project_generator,
      session_id: messageData.session_id,
      requirement: messageData.requirement
    }
    return Object.fromEntries(Object.entries(retryRequest).filter(([, value]) => value !== undefined))
  }

  const handleSendMessage = async (messageData, options = {}) => {
    const resume = Boolean(options && options.resume)
    if (!userStore.isLoggedIn) {
      handleRequireLogin()
      return
    }
    if (isLoading.value) return

    // 聊天里明确要求画图时转入绘画页，避免把绘画指令当成普通问答交给文本模型
    if (!resume && !options.fromQueue && !messageData.files?.length && !messageData.is_project_generator) {
      const imagePrompt = extractImagePrompt(messageData.prompt)
      if (imagePrompt && stageImageGeneration(imagePrompt)) {
        showSuccess('已打开 AI 绘画并填入提示词', 4000)
        router.push('/image-generate')
        return
      }
    }

    // 兜底校验（底部输入框已通过 validateSend 提前拦截并保留草稿）
    if (!(await validateSend(messageData))) return

    // 附件存在但全部缺少可用标识（典型是上传失败），继续发送会静默丢附件
    if (!messageData.is_project_generator && messageData.files && messageData.files.length > 0) {
      const usableFiles = messageData.files.filter(
        f => f.fileId || f.id || f.serverPath || f.server_path
      )
      if (usableFiles.length === 0) {
        showError('附件上传未成功，请移除后重新上传再发送，消息已保留', 6000)
        return
      }
    }

    // 断网时先入队，网络恢复后由 flushQueue 按序重发
    if (!options.fromQueue && !offlineQueue.isOnline.value) {
      offlineQueue.queueMessage(messageData)
      return
    }

    isLoading.value = true
    isStreamActive.value = true

    const requestId = `req_${Date.now()}_${Math.random().toString(36).slice(2, 11)}`
    streamManager.currentRequestId = requestId

    const abortController = streamManager.createAbortController(requestId)

    if (!currentConversationId.value && !messageData.is_project_generator) {
      const tempId = `temp_${Date.now()}`
      tempConversationId.value = tempId
      currentConversationId.value = tempId

      if (!resume) conversationHistory.value = []
      saveConversationToMap(tempId)

      setTimeout(() => {
        if (leftlistRef.value && leftlistRef.value.addNewHistoryItem) {
          const tempItem = {
            id: tempId,
            conversation_id: tempId,
            title: messageData.prompt.slice(0, 50) + '...',
            prompt: messageData.prompt,
            created_at: new Date().toISOString(),
            is_temp: true
          }
          leftlistRef.value.addNewHistoryItem(tempItem)
        }
      }, 100)
    }

    if (resume) {
      const lastMessage = conversationHistory.value[conversationHistory.value.length - 1]
      if (!lastMessage || lastMessage.prompt !== messageData.prompt) {
        conversationHistory.value.push({
          id: Date.now(),
          prompt: messageData.prompt,
          response: '',
          reasoning: '',
          isStreaming: true,
          chatStage: '正在恢复回答',
          hasThinking: false,
          thinkingOpen: !messageData.is_project_generator,
          projectThinkingOpen: false,
          isProjectGenerator: messageData.is_project_generator || false,
          thinkingContent: '',
          otherContent: '',
          files: messageData.files?.filter(f => f.category === 'image') || []
        })
      } else {
        lastMessage.isStreaming = true
        lastMessage.requestError = null
        lastMessage.retryRequest = null
        lastMessage.chatStage = lastMessage.chatStage || '正在恢复回答'
        lastMessage.response = ''
        lastMessage.reasoning = ''
      }
    } else {
      conversationHistory.value.push({
        id: Date.now(),
        prompt: messageData.prompt,
        response: '',
        reasoning: '',
        isStreaming: true,
        hasThinking: false,
        thinkingOpen: messageData.is_project_generator ? false : true,
        projectThinkingOpen: false,
        isProjectGenerator: messageData.is_project_generator || false,
        thinkingContent: '',
        otherContent: '',
        files: messageData.files?.filter(f => f.category === 'image') || []
      })
    }

    saveConversationToMap(currentConversationId.value)
    saveStateToStorage()

    const lastMessageIndex = conversationHistory.value.length - 1
    const currentMessageData = messageData
    const streamConversationId = conversationKey(currentConversationId.value)

    try {
      let response

      if (messageData.is_project_generator) {
        streamManager.saveStreamRequestState(
          {
            prompt: messageData.prompt,
            model: messageData.model,
            is_project_generator: true,
            session_id: messageData.session_id || `project_${Date.now()}`,
            requirement: messageData.prompt
          },
          messageData,
          null
        )

        const requestData = {
          session_id: messageData.session_id || `project_${Date.now()}`,
          requirement: messageData.prompt,
          model: messageData.model,
          api_key_token: apiKeyStore.siliconflowKey?.token
        }
        response = await api.stream('/agent/orchestrate/stream', requestData, abortController.signal)
      } else {
        const shouldSendConversationId =
          currentConversationId.value && !String(currentConversationId.value).startsWith('temp_')
        const sendConversationId = shouldSendConversationId
          ? parseInt(String(currentConversationId.value), 10)
          : null



        const requestData = {
          prompt: messageData.prompt,
          model: messageData.model || undefined,
          stream: true,
          use_reasoning: messageData.use_reasoning || false,
          search_mode: messageData.search_mode || 'auto',
          search_depth: messageData.search_depth || 'shallow',
          conversation_id: sendConversationId,
          api_key_token: apiKeyStore.siliconflowKey?.token
        }

        // 集成 Vision: 将附件文件传递给后端自动处理（以 file_id 为主，路径仅兼容旧数据）
        if (messageData.files && messageData.files.length > 0) {
          requestData.files = messageData.files
            .filter(f => f.fileId || f.id || f.serverPath || f.server_path)
            .map(f => ({
              file_id: f.fileId || f.id || null,
              server_path: f.serverPath || f.server_path || null,
              name: f.name,
              type: f.type,
              category: f.category || 'document'
            }))
        }

        streamManager.saveStreamRequestState(
          {
            prompt: requestData.prompt,
            model: requestData.model,
            stream: true,
            use_reasoning: requestData.use_reasoning,
            search_mode: requestData.search_mode,
            search_depth: requestData.search_depth,
            conversation_id: sendConversationId,
            files: requestData.files
          },
          messageData,
          currentConversationId.value
        )

        response = await api.stream('/chat', requestData, abortController.signal)
      }

      if (!response.ok) {
        let errorMessage = `HTTP error! status: ${response.status}`
        try {
          const errorData = await response.json()
          if (errorData.detail) {
            errorMessage += ` - ${errorData.detail}`
          }
        } catch (e) {
          console.error('无法解析错误响应:', response.statusText)
        }
        const requestError = new Error(errorMessage)
        requestError.status = response.status
        throw requestError
      }

      await consumeJsonStream(
        response,
        data => {
          if (currentMessageData.is_project_generator) {
            handleProjectGeneratorStream(data, lastMessageIndex)
          } else {
            handleChatStream(data, streamConversationId, lastMessageIndex, currentMessageData)
          }
        },
        { signal: abortController.signal }
      )

      streamUpdateBatcher.flush()

      if (currentMessageData.is_project_generator) {
        if (conversationHistory.value[lastMessageIndex]) {
          conversationHistory.value[lastMessageIndex].isStreaming = false
        }
      } else {
        const finalConversationKey = resolveStreamKey(streamConversationId)
        const streamHistory = conversationHistoryMap.value.get(finalConversationKey)
        if (streamHistory && streamHistory.length > 0) {
          const streamLastIndex = streamHistory.length - 1
           streamHistory[streamLastIndex].isStreaming = false
           streamHistory[streamLastIndex].chatStage = ''
          saveConversationToMap(finalConversationKey, streamHistory)

          if (String(currentConversationId.value) === finalConversationKey) {
            if (conversationHistory.value[streamLastIndex]) {
              conversationHistory.value[streamLastIndex].isStreaming = false
              conversationHistory.value[streamLastIndex].chatStage = ''
            }
          }
        }
      }
    } catch (error) {
      streamUpdateBatcher.flush()
      console.error('发送消息失败:', error)

      const failedConversationKey = resolveStreamKey(streamConversationId)
      const streamHistory = conversationHistoryMap.value.get(failedConversationKey)
      if (!pageUnloading && streamHistory && streamHistory.length > 0) {
        const streamLastIndex = streamHistory.length - 1
        const lastMessage = streamHistory[streamLastIndex]

        const isUserAbort = error.name === 'AbortError' && abortController.signal.aborted

        if (isUserAbort) {
          lastMessage.isStreaming = false
          const existingReasoning = lastMessage.reasoning || ''

          if (lastMessage.hasThinking && !lastMessage.thinkingClosed) {
            lastMessage.response += `</div></details>\n\n`
            lastMessage.thinkingClosed = true
          }

          const pausedLabel = currentMessageData.is_project_generator
            ? '已停止项目生成'
            : '已停止生成'
          if (!lastMessage.response.includes(pausedLabel)) {
            lastMessage.response += `\n\n${pausedLabel}`
          }
          if (existingReasoning && !existingReasoning.includes('已停止思考')) {
            lastMessage.reasoning =
              existingReasoning + '\n\n已停止思考'
          }
        } else {
          const requestError = normalizeRequestError(error)
          const hasPartialContent =
            (lastMessage.response && lastMessage.response.length > 0) ||
            (lastMessage.reasoning && lastMessage.reasoning.length > 0)

          if (lastMessage.hasThinking && !lastMessage.thinkingClosed) {
            lastMessage.response += `</div></details>\n\n`
            lastMessage.thinkingClosed = true
          }

          if (hasPartialContent) {
            const existingResponse = lastMessage.response || ''
            const existingReasoning = lastMessage.reasoning || ''

            if (!existingResponse.includes('出错：')) {
              lastMessage.response = existingResponse + `\n\n出错：${getRequestErrorMessage(error)}`
            }
            if (existingReasoning && !existingReasoning.includes('思考出错：')) {
              lastMessage.reasoning =
                existingReasoning + `\n\n思考出错：${getRequestErrorMessage(error)}`
              }
          } else {
            lastMessage.response = `请求失败：${requestError.message}`
          }
          lastMessage.requestError = requestError
          lastMessage.retryRequest = requestError.retryable ? createRetryRequest(currentMessageData) : null
        }

        lastMessage.isStreaming = false
        lastMessage.chatStage = ''
        saveConversationToMap(failedConversationKey)

        if (String(currentConversationId.value) === failedConversationKey) {
          if (conversationHistory.value[streamLastIndex]) {
            Object.assign(conversationHistory.value[streamLastIndex], lastMessage)
          }
        }
      }
    } finally {
      if (pageUnloading) {
        saveStateToStorage()
      } else {
        isLoading.value = false
        isStreamActive.value = false
        streamManager.clearStreamRequestState()

        if (
          !currentMessageData.is_project_generator &&
          leftlistRef.value &&
          leftlistRef.value.fetchHistory
        ) {
          leftlistRef.value.fetchHistory()
        }
      }
    }
  }

  // 离线队列接入实际发送链：恢复网络后按序重发队列消息
  offlineQueue.setSendCallback(async messageData => {
    if (isLoading.value) {
      // 抛错让队列保留消息，等下一次 flush 再发送
      throw new Error('正在生成回答，队列消息稍后重试')
    }
    // Key 在排队期间失效时同样抛错保留消息，避免恢复网络后静默丢弃
    if (!messageData.model && !apiKeyStore.hasSiliconflowKey) {
      await apiKeyStore.ensureKeysLoaded?.()
    }
    if (!messageData.model && !apiKeyStore.hasSiliconflowKey) {
      throw new Error('未配置 API Key/接口密钥，队列消息暂不发送')
    }
    await handleSendMessage(messageData, { fromQueue: true })
  })

  const toggleThinking = message => {
    if (message) {
      message.thinkingOpen = !message.thinkingOpen
    }
  }

  const handleProjectGeneratorStream = (data, lastIndex) => {
    if (!conversationHistory.value[lastIndex]) {
      console.warn('[WARN] Current message record not found:', lastIndex)
      return
    }

    const message = conversationHistory.value[lastIndex]

    switch (data.type) {
      case 'thinking':
        message.isProjectGenerator = true
        if (!message.reasoning) {
          message.reasoning = ''
        }
        message.reasoning += data.message || ''
        // 按 agent 分组存储 thinking
        if (!message.thinkingGroups) {
          message.thinkingGroups = {}
        }
        {
          const agent = data.agent || 'unknown'
          const model = data.model || ''
          if (!message.thinkingGroups[agent]) {
            message.thinkingGroups[agent] = { content: '', model: model }
          }
          message.thinkingGroups[agent].content += data.message || ''
          if (model && !message.thinkingGroups[agent].model) {
            message.thinkingGroups[agent].model = model
          }
        }
        break

      case 'status':
        message.isProjectGenerator = true
        message.response += `**${data.message}**\n\n`
        break

      case 'step_start':
        message.isProjectGenerator = true
        message.currentStep = data.step || 0
        message.maxSteps = data.max_steps || 0
        message.response += `**[步骤 ${data.step}/${data.max_steps}]** ${data.message}\n\n`
        break

      case 'step_end':
        message.isProjectGenerator = true
        message.response += `完成：${data.message}\n\n`
        break

      case 'file_create_start':
        message.isProjectGenerator = true
        message.response += `创建：${data.file_path}\n\n`
        break

      case 'file_created':
        message.isProjectGenerator = true
        message.filesCreated = (message.filesCreated || 0) + 1
        message.response += `完成：${data.file_path} (${data.file_size || ''})\n\n`
        break

      case 'file_error':
        message.isProjectGenerator = true
        message.response += `失败：${data.file_path}\n\n`
        break

      case 'file_skipped':
        message.isProjectGenerator = true
        message.response += `跳过：${data.file_path}\n\n`
        break

      case 'validation':
        message.isProjectGenerator = true
        if (data.status === 'passed') {
          message.response += `完成：${data.message}\n\n`
        } else if (data.status === 'failed') {
          message.response += `警告：${data.message}\n\n`
          if (data.missing_deps) {
            message.response += `警告：缺失依赖：${data.missing_deps.join(', ')}\n\n`
          }
        } else {
          message.response += `提示：${data.message}\n\n`
        }
        break

      case 'validation_progress':
        message.isProjectGenerator = true
        message.response += `提示：${data.message}\n\n`
        break

      case 'validation_complete':
        message.isProjectGenerator = true
        message.response += `完成：验证完成\n\n`
        break

      case 'complete': {
        message.isProjectGenerator = true
        if (data.result && data.result.output_dir) {
          message.outputDir = data.result.output_dir
        }
        const totalFiles = data.result?.total_files_created ?? data.total_files_created ?? 0
        message.filesCreated = totalFiles
        message.currentStep = data.step ?? data.total_steps ?? 0
        message.maxSteps = data.max_steps ?? data.total_steps ?? 0
        message.response += `\n---\n\n**项目生成完成**\n\n`
        message.response += `- 创建文件：${totalFiles} 个\n`
        message.response += `- 输出目录：${data.result?.output_dir ?? data.output_dir ?? '未知'}\n\n`
        message.isStreaming = false
        break
      }

      case 'error':
        message.isProjectGenerator = true
         message.response += `失败：生成失败：${data.message}\n\n`
        message.isStreaming = false
        break

      case 'dependency_check':
        message.isProjectGenerator = true
        message.response += `提示：依赖检查：${data.message}\n\n`
        break

      case 'structure_check':
        message.isProjectGenerator = true
        message.response += `提示：结构检查：${data.message}\n\n`
        break

      case 'tool_start':
        message.isProjectGenerator = true
        message.response += `提示：执行工具：${data.tool_name || data.message}\n\n`
        break

      case 'tool_result':
        message.isProjectGenerator = true
        message.response += `完成：${data.message}\n\n`
        break
    }
  }

  const handleChatStream = (data, streamConversationId, lastIndex, messageData) => {
    // 首轮数据里可能先返回 conversation_id，会话缓存随之换 key，
    // 后续事件必须回落到迁移后的会话，否则回复会静默丢失。
    const activeConversationKey = () => resolveStreamKey(streamConversationId)
    const streamHistory = conversationHistoryMap.value.get(activeConversationKey())
    if (!streamHistory) {
      console.warn('[WARN] Stream chat history not found:', streamConversationId)
      return
    }

    const history = streamHistory

    if (data.stage) {
      const labels = { parsing: '正在解析附件', searching: '正在搜索资料', answering: '正在生成回答' }
      if (data.stage === 'searching' && data.round) labels.searching = `正在搜索资料（第 ${data.round}/${data.total_rounds} 轮）`
      if (history[lastIndex]) {
        history[lastIndex].chatStage = ['completed', 'skipped', 'failed'].includes(data.status) ? '' : labels[data.stage] || data.stage
        if (['failed', 'skipped'].includes(data.status) && data.error) history[lastIndex].warnings = [...(history[lastIndex].warnings || []), data.error]
        if (data.sources) history[lastIndex].sources = data.sources
        if (data.model) history[lastIndex].model = data.model
        if (data.search_depth) history[lastIndex].searchDepth = data.search_depth
        if (String(currentConversationId.value) === activeConversationKey() && conversationHistory.value[lastIndex]) {
          Object.assign(conversationHistory.value[lastIndex], { chatStage: history[lastIndex].chatStage, sources: history[lastIndex].sources, warnings: history[lastIndex].warnings, model: history[lastIndex].model, searchDepth: history[lastIndex].searchDepth })
        }
      }
      return
    }

    // 后端错误
    if (data.error) {
      streamUpdateBatcher.flush()
      if (history[lastIndex]) {
        history[lastIndex].response = (history[lastIndex].response || '') + `\n\n出错：${data.error}`
        Object.assign(history[lastIndex], { response: history[lastIndex].response })
        if (String(currentConversationId.value) === activeConversationKey() && conversationHistory.value[lastIndex]) {
          Object.assign(conversationHistory.value[lastIndex], { response: history[lastIndex].response })
        }
      }
      return
    }

    if (data.usage && history[lastIndex]) {
      history[lastIndex].usage = data.usage
      if (String(currentConversationId.value) === activeConversationKey() && conversationHistory.value[lastIndex]) {
        conversationHistory.value[lastIndex].usage = data.usage
      }
    }

    if (data.conversation_id !== undefined) {
      const receivedConversationIdRef = data.conversation_id
      const oldConversationId = conversationKey(currentConversationId.value)
      currentConversationId.value = conversationKey(receivedConversationIdRef)

      if (oldConversationId && oldConversationId.startsWith('temp_')) {
        const cachedHistory = conversationHistoryMap.value.get(conversationKey(oldConversationId))
        if (cachedHistory) {
          conversationHistoryMap.value.set(
            conversationKey(receivedConversationIdRef),
            JSON.parse(JSON.stringify(cachedHistory))
          )
          conversationHistoryMap.value.delete(conversationKey(oldConversationId))

        }
      }

      if (tempConversationId.value) {
        tempConversationId.value = null
      }

      setTimeout(() => {
        if (leftlistRef.value && leftlistRef.value.addNewHistoryItem) {
          const newItem = {
            id: receivedConversationIdRef,
            conversation_id: parseInt(receivedConversationIdRef, 10),
            title: messageData.prompt.slice(0, 50) + '...',
            prompt: messageData.prompt,
            created_at: new Date().toISOString()
          }

          if (oldConversationId && oldConversationId.startsWith('temp_')) {
            if (leftlistRef.value.updateHistoryItem) {
              leftlistRef.value.updateHistoryItem(oldConversationId, newItem)
            }
          } else {
            leftlistRef.value.addNewHistoryItem(newItem)
          }
        }

        if (leftlistRef.value && leftlistRef.value.fetchHistory) {
          leftlistRef.value.fetchHistory()
        }
      }, 500)
      return
    }

    if (data.choices && data.choices[0] && history[lastIndex]) {
      const delta = data.choices[0].delta
      if (delta.tool_calls?.length) {
        const toolCalls = history[lastIndex].toolCalls || []
        delta.tool_calls.forEach(toolCall => {
          const index = toolCall.index ?? toolCalls.length
          const current = toolCalls[index] || { id: toolCall.id || '', name: '', arguments: '' }
          current.id = current.id || toolCall.id || ''
          current.name = current.name || toolCall.function?.name || ''
          current.arguments += toolCall.function?.arguments || ''
          toolCalls[index] = current
        })
        history[lastIndex].toolCalls = toolCalls
        if (String(currentConversationId.value) === activeConversationKey() && conversationHistory.value[lastIndex]) {
          conversationHistory.value[lastIndex].toolCalls = toolCalls
        }
      }
      streamUpdateBatcher.enqueue({
        key: `${streamConversationId}:${lastIndex}`,
        conversationId: streamConversationId,
        lastIndex,
        reasoningDelta: delta.reasoning_content || '',
        responseDelta: delta.reasoning_content ? '' : delta.content || ''
      })
    }
  }

  const abortStream = () => {
    if (isStreamActive.value) {
      streamManager.abortCurrentRequest()
    }
  }

  const handleDeleteHistory = conversationId => {
    const key = String(conversationId)
    conversationHistoryMap.value.delete(key)

    if (String(currentConversationId.value) !== key) return

    selectedHistoryItem.value = null
    currentConversationId.value = null
    tempConversationId.value = null
    conversationHistory.value = []
    localStorage.removeItem('chatState')
    streamManager.clearStreamRequestState()
  }

  const handleSelectHistory = async item => {
    if (!item) {
      selectedHistoryItem.value = null
      currentConversationId.value = null
      tempConversationId.value = null
      conversationHistory.value = []
      localStorage.removeItem('chatState')
      return
    }

    if (currentConversationId.value) {
      saveConversationToMap(currentConversationId.value)
    }

    selectedHistoryItem.value = item
    currentConversationId.value = conversationKey(item.conversation_id)

    const cachedHistory = getConversationFromMap(item.conversation_id)

    if (String(item.conversation_id).startsWith('temp_')) {
      if (cachedHistory) {
        conversationHistory.value = cachedHistory

      } else {
        conversationHistory.value = []
      }
      return
    }

    if (cachedHistory) {
      conversationHistory.value = cachedHistory

    } else {
      conversationHistory.value = []
      isHistoryLoading.value = true

      try {
        const convId = parseInt(item.conversation_id, 10)
        if (isNaN(convId) || convId <= 0) {
          conversationHistory.value = []
          isHistoryLoading.value = false
          return
        }
        const response = await api.post('/conversation/history', {
          conversation_id: convId,
          last_history_id: null,
          limit: 50
        })

        if (response.ok) {
          const data = await response.json()
          if (data.items && data.items.length > 0) {
            const historyItems = data.items.map(normalizeHistoryMessage)
            conversationHistory.value = historyItems
            saveConversationToMap(item.conversation_id)
          } else {
            conversationHistory.value = []
          }
        } else {
          console.error('[ERR] Load chat history failed:', response.status)
          conversationHistory.value = []
        }
      } catch (error) {
        console.error('[ERR] Load chat history exception:', error)
        conversationHistory.value = []
      } finally {
        isHistoryLoading.value = false
      }
    }
  }

  const handleLoadMoreHistory = async ({ conversation_id, last_history_id, limit }) => {
    try {
      const convId = parseInt(conversation_id, 10)
      if (isNaN(convId) || convId <= 0) return
      const response = await api.post('/conversation/history', {
        conversation_id: convId,
        last_history_id,
        limit
      })

      if (!response.ok) {
        console.error('[ERR] API error:', response.status)
        return
      }

      const data = await response.json()

      if (data.items && data.items.length > 0) {
        centerContentRef.value.prependHistory(data.items)
      }
    } catch (error) {
      console.error('[ERR] Load more history failed:', error.message)
    }
  }

  const handlePrependHistory = newMessages => {
    const normalizedMessages = newMessages.map(normalizeHistoryMessage)
    conversationHistory.value = [...normalizedMessages, ...conversationHistory.value]
    if (currentConversationId.value) {
      saveConversationToMap(currentConversationId.value)
    }
  }

  const handleNewConversation = () => {
    if (currentConversationId.value) {
      saveConversationToMap(currentConversationId.value)
    }

    selectedHistoryItem.value = null
    currentConversationId.value = null
    tempConversationId.value = null
    conversationHistory.value = []
    localStorage.removeItem('chatState')
    streamManager.clearStreamRequestState()
  }

  const resetWorkspaceForAccountChange = () => {
    handleNewConversation()
    conversationHistoryMap.value.clear()
  }

  const handleLogin = async () => {
    const refreshHistory = leftlistRef.value?.fetchHistory
    resetWorkspaceForAccountChange()
    if (homeDrawerOpen.value) {
      await closeHomeDrawer()
    }
    if (pendingTool.value) {
      openWorkspaceTool(pendingTool.value)
      pendingTool.value = null
    }
    try {
      await refreshHistory?.(true)
    } catch (error) {
      console.error('[ERR] Refresh history after login failed:', error?.message || error)
    }
    const queryTarget = loginRedirectTarget.value
    const storedTarget = consumeLoginRedirect()
    const target = queryTarget || storedTarget
    if (target) {
      router.push(target)
    }
  }

  const handleLogout = () => {
    // 中断仍在进行的流式生成，避免登出后旧请求继续写入会话
    if (isStreamActive.value) {
      streamManager.abortCurrentRequest()
      isStreamActive.value = false
    }
    resetWorkspaceForAccountChange()
    navigationStore.hideAllTools()
  }

  const restoreStream = async () => {
    let savedState = streamManager.getStreamRequestState()
    const lastMessage = conversationHistory.value[conversationHistory.value.length - 1]

    if ((!savedState || !savedState.isStreaming) && lastMessage?.isStreaming && lastMessage.prompt) {
      savedState = {
        isStreaming: true,
        conversationId: currentConversationId.value,
        requestData: {
          prompt: lastMessage.prompt,
          stream: true,
          search_mode: lastMessage.searchMode || 'auto',
          search_depth: lastMessage.searchDepth || 'shallow'
        },
        messageData: {
          prompt: lastMessage.prompt,
          search_mode: lastMessage.searchMode || 'auto',
          search_depth: lastMessage.searchDepth || 'shallow'
        }
      }
    }

    if (!savedState || !savedState.isStreaming) {
      return
    }

    if (savedState.requestData?.is_project_generator) {
      streamManager.clearStreamRequestState()
      return
    }

    if (savedState.conversationId) {
      currentConversationId.value = String(savedState.conversationId)
      if (String(savedState.conversationId).startsWith('temp_')) {
        tempConversationId.value = String(savedState.conversationId)
      }
    }

    const messageData = {
      prompt: savedState.messageData?.prompt || savedState.requestData?.prompt,
      model: savedState.messageData?.model || savedState.requestData?.model,
      use_reasoning: savedState.messageData?.use_reasoning || savedState.requestData?.use_reasoning || false,
      search_mode: savedState.messageData?.search_mode || savedState.requestData?.search_mode || 'auto',
      search_depth: savedState.messageData?.search_depth || savedState.requestData?.search_depth || 'shallow',
      files: savedState.messageData?.files || savedState.requestData?.files
    }

    if (!messageData.prompt) {
      streamManager.clearStreamRequestState()
      return
    }

    await handleSendMessage(messageData, { resume: true })
  }

  const _cleanupFns = []

  onMounted(async () => {
    // 加载 API Key 数据
    apiKeyStore.loadFromStorage()
    
    navigationStore.restoreNavigationFromStorage()
    await openToolFromQuery()
    await promptLoginRequired()
    await restoreStateFromStorage()
    await restoreStream()

    const onBeforeUnload = () => {
      pageUnloading = true
      saveStateToStorage()
      navigationStore.saveNavigationToStorage()
    }
    window.addEventListener('beforeunload', onBeforeUnload)
    _cleanupFns.push(() => window.removeEventListener('beforeunload', onBeforeUnload))
    window.addEventListener('keydown', handleHomeDrawerKeydown)
    _cleanupFns.push(() => window.removeEventListener('keydown', handleHomeDrawerKeydown))

    _cleanupFns.push(register('mod+k', () => {
      nextTick(() => {
        const textarea = bottominputRef.value?.textareaRef
        if (textarea) {
          textarea.focus()
        }
      })
    }))

    _cleanupFns.push(register('mod+enter', () => {
      if (bottominputRef.value) {
        bottominputRef.value.sendMessage?.()
      }
    }))

    _cleanupFns.push(register('escape', () => {
      if (showShortcutsHelp.value) {
        showShortcutsHelp.value = false
        return
      }
      leftlistRef.value?.closeToolkitMenu?.()
      navigationStore.hideAllTools()
      if (showMessageEditor.value) {
        handleCancelEdit()
      }
    }))

    _cleanupFns.push(register('mod+n', () => {
      handleNewConversation()
    }))

    _cleanupFns.push(register('mod+shift+l', () => {
      if (leftlistRef.value) {
        leftlistRef.value.toggleCollapse?.()
      }
    }))

    _cleanupFns.push(register('/', () => {
      if (leftlistRef.value) {
        leftlistRef.value.showSearchBox = true
        nextTick(() => {
          const searchInput = document.querySelector('.search-input')
          if (searchInput) searchInput.focus()
        })
      }
    }, { allowInInput: false }))

    _cleanupFns.push(register('mod+b', () => {
      navigationStore.toggleCollapse()
    }))

    _cleanupFns.push(register('shift+/', () => {
      showShortcutsHelp.value = true
    }))
  })

  onUnmounted(() => {
    _cleanupFns.forEach(fn => fn())
    _cleanupFns.length = 0
    if (pageUnloading) {
      saveStateToStorage()
    } else {
      streamManager.cleanup()
    }
    streamUpdateBatcher.dispose()
  })
</script>

<style lang="css" scoped>
  .main-layout {
    display: flex;
    flex-direction: row;
    width: 100%;
    flex: 1;
    min-height: 0;
    background: var(--bg-primary);
    overflow: hidden;
  }

  .mobile-home-toolbar,
  .mobile-home-scrim {
    display: none;
  }

  .main-content {
    flex: 1;
    display: flex;
    flex-direction: column;
    min-width: 0;
    min-height: 0;
    overflow: hidden;
    background: var(--bg-primary);
  }

  .bottom-wrapper {
    position: relative;
    z-index: 100;
    flex-shrink: 0;
    flex-basis: auto;
    padding: 12px 24px max(16px, env(safe-area-inset-bottom));
    background: var(--bg-primary);
  }

  .key-setup-notice {
    display: flex;
    align-items: center;
    gap: 10px;
    width: min(100%, 760px);
    margin: 0 auto 10px;
    padding: 10px 12px;
    border: 1px solid var(--color-danger-200, #fecaca);
    border-radius: var(--radius-card);
    background: var(--color-danger-50, #fef2f2);
    color: var(--color-danger-600, #dc2626);
    font-size: 13px;
  }

  .key-setup-notice > svg {
    width: 18px;
    height: 18px;
    flex-shrink: 0;
  }

  .key-setup-copy {
    display: flex;
    flex: 1;
    flex-wrap: wrap;
    gap: 2px 8px;
    align-items: baseline;
    min-width: 0;
  }

  .key-setup-copy strong {
    font-weight: 600;
  }

  .key-setup-copy span {
    color: var(--text-secondary);
  }

  .key-setup-action {
    flex-shrink: 0;
    padding: 6px 12px;
    border: 1px solid currentColor;
    border-radius: var(--radius-control);
    background: transparent;
    color: inherit;
    font-size: 13px;
    cursor: pointer;
  }

  .key-setup-action:hover {
    background: var(--color-danger-100, #fee2e2);
  }

  @media (max-width: 768px) {
    .main-layout {
      position: relative;
      flex-direction: column;
    }

    .mobile-home-toolbar {
      display: flex;
      align-items: center;
      justify-content: flex-start;
      gap: 8px;
      min-height: 48px;
      padding: 4px 12px;
      border-bottom: 1px solid var(--control-border);
      background: var(--surface-app);
      z-index: 90;
    }

    .mobile-home-menu {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 6px;
      min-width: var(--control-min-size);
      min-height: var(--control-min-size);
      border: 1px solid var(--control-border);
      border-radius: var(--radius-md);
      background: var(--surface-subtle);
      color: var(--content-primary);
      cursor: pointer;
    }

    .mobile-home-title {
      margin-right: auto;
      color: var(--content-primary);
      font-size: var(--text-lg);
      font-weight: 600;
    }

    .mobile-home-login {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      min-width: var(--control-min-size);
      min-height: var(--control-min-size);
      padding: 0 12px;
      border: 1px solid var(--primary-500, #3b82f6);
      border-radius: var(--radius-md);
      background: var(--primary-500, #3b82f6);
      color: #fff;
      font-size: var(--text-sm);
      font-weight: 600;
      cursor: pointer;
    }

    .main-layout > :deep(#leftlist) {
      position: fixed;
      inset: 0 auto 0 0;
      z-index: 120;
      width: min(86vw, 340px);
      transform: translateX(-105%);
      transition: transform var(--motion-base);
      box-shadow: var(--shadow-md);
      overflow-y: auto;
      overscroll-behavior: contain;
      -webkit-overflow-scrolling: touch;
    }

    .main-layout > :deep(#leftlist.mobile-home-drawer-open) {
      transform: translateX(0);
    }

    .mobile-home-scrim {
      display: block;
      position: fixed;
      inset: 0;
      z-index: 110;
      border: 0;
      background: rgb(15 23 42 / 44%);
    }

    .main-content {
      flex: 1;
      min-height: 0;
    }

    .bottom-wrapper {
      padding: 8px 10px max(10px, env(safe-area-inset-bottom));
    }
  }
</style>
