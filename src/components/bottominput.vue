<template>
  <div
    class="bottom-input-container"
    :class="{ collapsed: isCollapsed }"
    role="region"
    aria-label="消息输入区域"
  >
    <!-- 展开按钮（折叠时显示） -->
    <button
      v-show="isCollapsed"
      class="expand-btn"
      aria-label="展开输入框"
      @click="toggleCollapse"
    >
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true">
        <path d="M12 3v18M3 12h18" />
      </svg>
    </button>

    <div class="input-content" :class="{ collapsed: isCollapsed }">
      <!-- 配置选项区域 -->
      <div
        v-if="showConfig"
        id="composer-config-panel"
        class="config-panel"
        role="dialog"
        aria-label="输入设置"
      >
        <div class="config-panel-header">
          <div>
            <strong>输入设置</strong>
            <span>模型、联网与推理偏好</span>
          </div>
          <button class="config-panel-close" type="button" aria-label="关闭输入设置" @click="showConfig = false">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">
              <path d="m6 6 12 12M18 6 6 18" />
            </svg>
          </button>
        </div>
        <div class="config-row">
          <!-- 深度思考开关 -->
          <label class="config-item" :class="{ on: useReasoning }">
            <input
              v-model="useReasoning"
              type="checkbox"
              class="config-checkbox"
              aria-describedby="reasoning-tooltip"
            />
            <span class="config-label">深度思考</span>
            <span id="reasoning-tooltip" class="config-tooltip" role="tooltip">启用后，AI会先进行推理分析</span>
          </label>
          <label class="config-item" :class="{ on: searchMode !== 'off' }">
            <span class="config-label">联网</span>
            <select v-model="searchMode" class="config-select" aria-label="联网模式" title="自动判断：代码和讲解类问题不搜；始终开启：每次都搜">
              <option value="auto">自动判断</option>
              <option value="on">始终开启</option>
              <option value="off">关闭</option>
            </select>
          </label>
          <label class="config-item" :class="{ on: searchMode !== 'off' && searchDepth === 'multi', disabled: searchMode === 'off' }">
            <span class="config-label">搜索深度</span>
            <select v-model="searchDepth" class="config-select" aria-label="搜索深度" :disabled="searchMode === 'off'" title="浅搜索一轮；多轮根据首轮结果再搜索一轮">
              <option value="shallow">浅搜索</option>
              <option value="multi">多轮搜索（两轮）</option>
            </select>
          </label>
          <label class="config-item model-item">
            <span class="config-label">模型</span>
            <select v-model="selectedModel" class="config-select" aria-label="选择模型" title="不指定时由服务端按问题自动选择">
              <option value="">自动选择</option>
              <option v-for="model in availableModels" :key="model.id" :value="model.id">
                {{ model.name }}
              </option>
            </select>
          </label>
        </div>
      </div>

      <!-- 需求联想面板 -->
      <div v-if="associations.length > 0" class="associations-panel" role="list" aria-label="需求联想">
        <div class="associations-header">
          <span class="associations-title">需求联想</span>
          <button class="associations-close" aria-label="关闭联想" @click="associations = []">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
              <line x1="18" y1="6" x2="6" y2="18" />
              <line x1="6" y1="6" x2="18" y2="18" />
            </svg>
          </button>
        </div>
        <div class="associations-list">
          <div
            v-for="(item, index) in associations"
            :key="index"
            class="association-item"
            :class="{ confirmed: item.confirmed }"
            @click="selectAssociation(item)"
          >
            <span class="association-type">{{ item.category }}</span>
            <span class="association-text">{{ item.content }}</span>
            <span v-if="item.confirmed" class="association-check">✓</span>
          </div>
        </div>
      </div>

      <!-- 已添加文件列表 -->
      <div
        v-if="attachedFiles.length > 0"
        class="attached-files"
        role="list"
        aria-label="已附加的文件"
      >
        <FilePreview
          v-for="(file, index) in attachedFiles"
          :key="file.id"
          :file="file"
          @remove="removeFile(index)"
        />
      </div>

      <!-- 输入框区域 -->
      <div ref="inputWrapperRef" class="input-wrapper">
        <FileDropZone ref="dropZoneRef" @files-dropped="handleFilesDropped" />
        <textarea
          ref="textareaRef"
          v-model="inputMessage"
          class="chat-input"
          :placeholder="composerPlaceholder"
          :disabled="props.isStreaming"
          aria-label="消息输入框"
          :aria-disabled="props.isStreaming"
          rows="1"
          @keydown.enter.exact.prevent="handleEnter"
          @keydown.enter.ctrl="sendMessage"
          @input="handleInput"
        />
        <div class="composer-actions">
        <span
          class="composer-summary"
          :title="`${useReasoning ? '深度思考' : '标准回答'} · ${selectedModel ? getModelLabel(selectedModel) : '自动模型'} · ${searchMode === 'off' ? '联网关闭' : searchMode === 'on' ? '联网开启' : '按需联网'}`"
        >
          {{ useReasoning ? '深度思考' : '标准回答' }}
          <span> · {{ selectedModel ? getModelLabel(selectedModel) : '自动模型' }} · {{ searchMode === 'off' ? '联网关闭' : searchMode === 'on' ? '联网开启' : '按需联网' }}{{ searchMode !== 'off' && searchDepth === 'multi' ? ' · 两轮搜索' : '' }}</span>
        </span>
        <!-- 发送/取消按钮 -->
        <template v-if="!isStreaming">
          <button
            class="send-btn"
            :disabled="!inputMessage.trim() || !userStore.isLoggedIn"
            :aria-label="!userStore.isLoggedIn ? '请先登录' : '发送消息'"
            :title="!userStore.isLoggedIn ? '请先登录' : '发送消息'"
            @click="sendMessage"
          >
            <span class="send-icon" aria-hidden="true">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="m3 11 18-9-9 18-2-7-7-2Z" /></svg>
            </span>
          </button>
        </template>
        <!-- 停止按钮：仅在流式输出时显示 -->
        <button
          v-else
          class="stop-btn"
          aria-label="停止输出"
          title="停止输出"
          @click="stopStream"
        >
          <span class="stop-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="currentColor"><rect x="6" y="6" width="12" height="12" rx="2" /></svg></span>
        </button>

        <!-- 配置面板开关 -->
        <button
          class="config-toggle"
          :class="{ active: showConfig }"
          :aria-label="'设置' + (showConfig ? '，已展开' : '，已收起')"
          :aria-expanded="showConfig"
          aria-controls="composer-config-panel"
          title="设置"
          @click="showConfig = !showConfig"
        >
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">
            <circle cx="12" cy="12" r="3" />
            <path
              d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 0 1 0 2.83 2 2 0 0 1-2.83 0l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 0 1-2 2 2 2 0 0 1-2-2v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 0 1-2.83 0 2 2 0 0 1 0-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 0 1-2-2 2 2 0 0 1 2-2h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 0 1 0-2.83 2 2 0 0 1 2.83 0l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 0 1 2-2 2 2 0 0 1 2 2v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 0 1 2.83 0 2 2 0 0 1 0 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9a1.65 1.65 0 0 0 1.51 1H21a2 2 0 0 1 2 2 2 2 0 0 1-2 2h-.09a1.65 1.65 0 0 0-1.51 1z"
            />
          </svg>
          <span class="config-toggle-label">设置</span>
        </button>

        <!-- 文件上传按钮 -->
        <input
          ref="fileInputRef"
          type="file"
          multiple
          accept="image/*,.js,.ts,.jsx,.tsx,.py,.java,.c,.cpp,.go,.rs,.rb,.php,.vue,.html,.css,.scss,.json,.yaml,.yml,.xml,.sql,.sh,.md,.txt,.pdf,.doc,.docx,.xls,.xlsx,.csv"
          class="hidden-file-input"
          @change="handleFileSelect"
        />
        <button
          class="upload-btn"
          aria-label="上传文件或图片"
          title="上传文件/图片供 AI 分析"
          @click="triggerFileUpload"
        >
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true">
            <path d="M21.44 11.05l-9.19 9.19a6 6 0 0 1-8.49-8.49l9.19-9.19a4 4 0 0 1 5.66 5.66l-9.2 9.19a2 2 0 0 1-2.83-2.83l8.49-8.48" />
          </svg>
        </button>

        <!-- 折叠按钮 -->
        <button
          class="collapse-btn"
          aria-label="收起输入框"
          title="收起输入框"
          @click="toggleCollapse"
        >
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true">
            <path d="M18 15l-6-6-6 6" />
          </svg>
        </button>
        </div>
      </div>
    </div>
  </div>
</template>

<script setup>
  import { ref, reactive, watch, computed, nextTick, onMounted, onUnmounted } from 'vue'
  import { useNavigationStore } from '@/stores/navigation'
  import { useUserStore } from '@/stores/user'
  import { api } from '@/utils/api/index'
  import FileDropZone from './FileDropZone.vue'
  import FilePreview from './FilePreview.vue'
  import { useToast } from '@/composables/useToast'
  import { createImageThumbnailInfo } from '@/utils/imageThumbnail'

  const navigationStore = useNavigationStore()
  const userStore = useUserStore()
  const { success, warning, error: showError } = useToast()

  const inputMessage = ref('')
  const useReasoning = ref(false)
  const searchMode = ref('auto')
  const searchDepth = ref('shallow')
  const selectedModel = ref('')
  const availableModels = ref([])
  const showConfig = ref(false)
  const textareaRef = ref(null)
  const inputWrapperRef = ref(null)
  const dropZoneRef = ref(null)
  const fileInputRef = ref(null)
  const attachedFiles = ref([])
  const associations = ref([])
  const isTouchInput = ref(false)
  let associationFetchTimer = null
  let touchInputQuery = null

  let fileCounter = 0

  const codeExtensions = [
    'js', 'ts', 'jsx', 'tsx', 'py', 'java', 'c', 'cpp', 'go', 'rs', 'rb',
    'php', 'vue', 'html', 'css', 'scss', 'json', 'yaml', 'yml', 'xml', 'sql', 'sh', 'md', 'txt'
  ]

  const imageTypes = ['image/jpeg', 'image/png', 'image/gif', 'image/webp', 'image/svg+xml']

  const getModelLabel = modelId => {
    const model = availableModels.value.find(m => m.id === modelId)
    return model?.name || modelId
  }

  // 加载可聊天的模型，供用户覆盖服务端的自动选择
  const loadModels = async () => {
    try {
      if (typeof api.get !== 'function') return
      const resp = await api.get('/api/v1/models/')
      if (!resp?.ok) return
      const data = await resp.json()
      const nonChatTags = ['嵌入', '重排序', '检索', '语音', 'ASR', 'OCR', '视觉', '绘画', '翻译']
      availableModels.value = (data.models || []).filter(
        m => !(m.tags || []).some(tag => nonChatTags.includes(tag))
      )
    } catch (e) {
      availableModels.value = []
    }
  }

  // 从 navigation store 获取折叠状态
  const isCollapsed = computed(() => navigationStore.isBottomInputCollapsed)

  // 切换折叠状态
  const toggleCollapse = () => {
    navigationStore.toggleBottomInputCollapsed()
  }

  // 接收父组件传入的流式状态
  const props = defineProps({
    isStreaming: { type: Boolean, default: false },
    // 发送前的异步校验；返回 false 时保留草稿与附件（例如未配置 API Key）
    validateSend: { type: Function, default: null }
  })

  const emit = defineEmits(['send', 'stop', 'require-login'])

  const composerPlaceholder = computed(() => {
    if (!userStore.isLoggedIn) return '请先登录以发送消息...'
    if (props.isStreaming) return '正在生成，请稍候...'
    if (useReasoning.value) {
      return isTouchInput.value ? '深度思考模式，请输入需求，点击发送...' : '深度思考模式，请输入需求...'
    }
    return isTouchInput.value
      ? '输入消息，点击发送...'
      : '输入消息，按 Enter 发送，Shift + Enter 换行...'
  })

  const syncTouchInput = event => {
    isTouchInput.value = Boolean(event.matches)
  }

  // 需求联想：输入较长时自动获取联想建议
  watch(
    () => inputMessage.value,
    newText => {
      if (associationFetchTimer) {
        clearTimeout(associationFetchTimer)
      }

      if (newText.length < 20) {
        associations.value = []
        return
      }

      associationFetchTimer = setTimeout(async () => {
        try {
          const result = await api.getRequirementAssociations(newText)
          const items = result.associations || result.items || []
          if (items.length > 0) {
            associations.value = items.slice(0, 5)
          } else {
            associations.value = []
          }
        } catch (e) {
          associations.value = []
        }
      }, 800)
    }
  )

  // 停止流式输出
  const stopStream = () => {
    if (props.isStreaming) {
      emit('stop')
    }
  }

  // 选择联想项，追加到输入框
  const selectAssociation = item => {
    // 后端联想项字段为 content/category（无 text/id/type）。
    const text = item.content || item.text || ''
    if (text) {
      inputMessage.value += '\n' + text
    }
    item.confirmed = true
    setTimeout(() => {
      associations.value = associations.value.filter(a => a !== item)
    }, 300)
  }

  // 处理深度思考变化
  function triggerFileUpload() {
    fileInputRef.value?.click()
  }

  const MAX_FILE_SIZE = 100 * 1024 * 1024 // 100MB
  const MIN_IMAGE_DIMENSION = 16

  async function handleFileSelect(event) {
    const files = Array.from(event.target.files || [])
    if (files.length === 0) return
    await processFiles(files)
    event.target.value = ''
  }

  async function handleFilesDropped(files) {
    await processFiles(files)
  }

  async function processFiles(files) {
    for (const file of files) {
      try {
        await processFile(file)
      } catch (err) {
        console.error('[ERROR] File processing failed:', err)
        showError(`文件处理失败：${file.name}`)
      }
    }
  }

  // 浏览器对非 ASCII 文件名的 multipart 编码行为不一致，上传时使用 ASCII 安全名，
  // 展示名仍保留用户原始文件名。
  function createUploadFile(file) {
    const originalName = String(file.name || '').normalize('NFC')
    const extension = originalName.match(/\.([A-Za-z0-9]{1,10})$/)?.[1]?.toLowerCase()
    const randomId = globalThis.crypto?.randomUUID?.()
      || `${Date.now()}-${Math.random().toString(16).slice(2)}`
    const safeName = `upload-${randomId}${extension ? `.${extension}` : ''}`

    if (typeof File === 'undefined') return file
    return new File([file], safeName, {
      type: file.type,
      lastModified: file.lastModified
    })
  }

  function describeUploadError(err, file) {
    const detail = String(err?.message || '').trim()
    const limit = detail.match(/(\d+)\s*MB/i)?.[1]
    const tooLarge = err?.status === 413 || /文件大小超过限制|文件过大|超过.*限制|too large|request entity/i.test(detail)

    if (tooLarge) {
      return `文件过大${limit ? `（上限 ${limit} MB）` : ''}：${file.name}`
    }
    if (/不支持|不允许|unsupported/i.test(detail)) {
      return `不支持的文件类型：${file.name}`
    }
    if (/超时|timeout/i.test(detail)) {
      return `上传超时，请检查网络后重试：${file.name}`
    }
    if (/^上传失败$/.test(detail)) {
      return `上传失败：${file.name}`
    }
    return `上传失败：${file.name}${detail ? `（${detail}）` : ''}`
  }

  async function uploadAttachment(fileObj, file, successLabel) {
    const controller = typeof AbortController !== 'undefined' ? new AbortController() : null
    const startedAt = Date.now()
    fileObj.uploadController = controller
    fileObj.uploadProgress = 0
    fileObj.uploadElapsedSeconds = 0
    const elapsedTimer = setInterval(() => {
      fileObj.uploadElapsedSeconds = Math.floor((Date.now() - startedAt) / 1000)
    }, 1000)

    try {
      const result = await api.uploadFile(createUploadFile(file), null, {
        signal: controller?.signal,
        onProgress: ({ percent }) => {
          if (Number.isFinite(percent)) fileObj.uploadProgress = percent
        }
      })
      if (fileObj.canceled) return
      fileObj.serverId = result.id
      fileObj.serverPath = result.file_path
      fileObj.fileId = result.id
      fileObj.downloadUrl = result.download_url
      fileObj.uploading = false
      fileObj.uploadProgress = 100
      success(`${successLabel}：${file.name}`)
    } catch (err) {
      if (fileObj.canceled || err?.isCanceled || err?.name === 'AbortError' || err?.code === 'REQUEST_ABORTED') return
      fileObj.uploading = false
      fileObj.uploadError = true
      fileObj.uploadErrorMessage = describeUploadError(err, file)
      showError(fileObj.uploadErrorMessage)
    } finally {
      clearInterval(elapsedTimer)
      delete fileObj.uploadController
    }
  }

  async function processFile(file) {
    if (file.size > MAX_FILE_SIZE) {
      showError(`文件大小超过 100MB 限制：${file.name}`)
      return
    }

    if (imageTypes.includes(file.type)) {
      let thumbnail = ''
      let imageWidth = 0
      let imageHeight = 0
      try {
        const info = await createImageThumbnailInfo(file)
        thumbnail = info.thumbnail
        imageWidth = info.width
        imageHeight = info.height
      } catch (error) {
        console.warn('[WARN] Image thumbnail generation failed:', error)
      }
      const fileObj = reactive({
        id: ++fileCounter,
        name: file.name,
        size: file.size,
        type: file.type,
        file: file,
        category: 'image',
        uploading: true,
        preview: URL.createObjectURL(file),
        thumbnail,
        imageWidth,
        imageHeight
      })
      attachedFiles.value.push(fileObj)

      if (imageWidth && imageHeight && Math.min(imageWidth, imageHeight) < MIN_IMAGE_DIMENSION) {
        const sizeMessage =
          `图片尺寸过小（${imageWidth}×${imageHeight}），建议至少 ` +
          `${MIN_IMAGE_DIMENSION}×${MIN_IMAGE_DIMENSION} 像素：${file.name}`
        fileObj.imageWarning = sizeMessage
        warning(sizeMessage, 6000)
      }

      await uploadAttachment(fileObj, file, '图片上传成功')
    } else if (isCodeFile(file)) {
      const fileObj = reactive({
        id: ++fileCounter,
        name: file.name,
        size: file.size,
        type: file.type,
        file: file,
        category: 'code',
        uploading: true
      })
      attachedFiles.value.push(fileObj)

      await uploadAttachment(fileObj, file, '代码文件上传成功')
    } else {
      const fileObj = reactive({
        id: ++fileCounter,
        name: file.name,
        size: file.size,
        type: file.type,
        file: file,
        category: 'document',
        uploading: true
      })
      attachedFiles.value.push(fileObj)

      await uploadAttachment(fileObj, file, '文件上传成功')
    }
    adjustTextareaHeight()
  }

  function isCodeFile(file) {
    const ext = file.name.split('.').pop().toLowerCase()
    return codeExtensions.includes(ext)
  }

  function removeFile(index) {
    const f = attachedFiles.value[index]
    if (f?.uploading) {
      f.canceled = true
      f.uploadController?.abort?.()
    }
    if (f?.preview) {
      URL.revokeObjectURL(f.preview)
    }
    attachedFiles.value.splice(index, 1)
  }

  const sendMessage = async () => {
    if (!inputMessage.value.trim() && attachedFiles.value.length === 0) {
      warning('请输入内容')
      return
    }

    if (!userStore.isLoggedIn) {
      emit('require-login')
      return
    }

    const uploadingFiles = attachedFiles.value.filter(f => f.uploading)
    if (uploadingFiles.length > 0) {
      showError('文件正在上传中，请稍后再发送')
      return
    }

    const failedFiles = attachedFiles.value.filter(f => f.uploadError)
    if (failedFiles.length > 0) {
      showError(`有 ${failedFiles.length} 个附件上传失败，请移除后重新上传再发送`)
      return
    }

    const messageData = {
      prompt: inputMessage.value,
      model: selectedModel.value || undefined,
      use_reasoning: useReasoning.value,
      search_mode: searchMode.value,
      search_depth: searchDepth.value,
      files: attachedFiles.value.map(f => ({
        id: f.serverId || null,
        fileId: f.fileId || f.serverId || null,
        name: f.name,
        size: f.size,
        type: f.type,
        category: f.category,
        serverPath: f.serverPath || null,
        thumbnail: f.thumbnail || null,
        originalUrl: f.downloadUrl || null
      }))
    }

    if (props.validateSend) {
      const accepted = await props.validateSend(messageData)
      if (!accepted) return
    }

    emit('send', messageData)

    for (const f of attachedFiles.value) {
      if (f.preview) {
        URL.revokeObjectURL(f.preview)
      }
    }
    inputMessage.value = ''
    attachedFiles.value = []
    const textarea = textareaRef.value
    if (textarea) {
      textarea.style.height = '48px'
    }
  }

  // Enter 发送，Shift+Enter 由浏览器保留为换行。
  const handleEnter = event => {
    if (props.isStreaming || event?.isComposing) return
    event.preventDefault()
    sendMessage()
  }

  // 处理输入事件，自动调整高度
  const handleInput = () => {
    adjustTextareaHeight()
  }

  // 自动调整textarea高度
  const adjustTextareaHeight = () => {
    const textarea = textareaRef.value
    if (!textarea) return

    textarea.style.height = 'auto'

    const newHeight = Math.min(textarea.scrollHeight, 200)
    textarea.style.height = newHeight + 'px'
  }

  onMounted(() => {
    if (inputWrapperRef.value) {
      dropZoneRef.value?.setupDropZone(inputWrapperRef.value)
    }
    if (typeof window.matchMedia === 'function') {
      touchInputQuery = window.matchMedia('(pointer: coarse), (max-width: 768px)')
      syncTouchInput(touchInputQuery)
      touchInputQuery.addEventListener?.('change', syncTouchInput)
    }
    loadModels()
  })

  onUnmounted(() => {
    if (inputWrapperRef.value) {
      dropZoneRef.value?.cleanupDropZone(inputWrapperRef.value)
    }
    for (const file of attachedFiles.value) {
      if (file.uploading) {
        file.canceled = true
        file.uploadController?.abort?.()
      }
      if (file.preview) {
        URL.revokeObjectURL(file.preview)
      }
    }
    if (associationFetchTimer) {
      clearTimeout(associationFetchTimer)
    }
    touchInputQuery?.removeEventListener?.('change', syncTouchInput)
  })

  defineExpose({
    sendMessage,
    textareaRef
  })
</script>

<style scoped>
  :root {
    --input-bg: rgba(255, 255, 255, 0.95);
    --border-color: #e2e8f0;
    --shadow-sm: 0 1px 2px 0 rgba(0, 0, 0, 0.05);
    --shadow-md: 0 4px 6px -1px rgba(0, 0, 0, 0.1);
    --shadow-lg: 0 10px 15px -3px rgba(0, 0, 0, 0.1);
  }

  /* 需求联想面板 */
  .associations-panel {
    margin: 8px 16px 0;
    background: var(--bg-secondary);
    border: 1px solid var(--border-color);
    border-radius: var(--radius-control);
    max-height: 200px;
    overflow-y: auto;
  }

  .associations-header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 8px 12px;
    border-bottom: 1px solid var(--border-color);
  }

  .associations-title {
    font-size: 13px;
    font-weight: 500;
    color: var(--text-primary);
  }

  .associations-close {
    background: none;
    border: none;
    cursor: pointer;
    color: var(--text-tertiary);
    padding: 2px;
  }

  .associations-close:hover {
    color: var(--text-primary);
  }

  .associations-list {
    padding: 4px;
  }

  .association-item {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 8px 10px;
    border-radius: var(--radius-control);
    cursor: pointer;
    transition: background 150ms ease;
  }

  .association-item:hover {
    background: var(--bg-tertiary);
  }

  .association-item.confirmed {
    opacity: 0.5;
    pointer-events: none;
  }

  .association-type {
    font-size: 12px;
    padding: 2px 6px;
    background: var(--accent-blue);
    color: #fff;
    border-radius: var(--radius-control);
    white-space: nowrap;
  }

  .association-text {
    flex: 1;
    font-size: 13px;
    color: var(--text-secondary);
  }

  .association-check {
    color: var(--accent-green);
    font-weight: bold;
  }

  /* 焦点可见样式 */
  :focus-visible {
    outline: 2px solid var(--color-primary-600);
    outline-offset: 2px;
  }

  .expand-btn:focus-visible,
  .send-btn:focus-visible,
  .stop-btn:focus-visible,
  .config-toggle:focus-visible,
  .collapse-btn:focus-visible {
    outline: 2px solid var(--color-primary-600);
    outline-offset: 2px;
    box-shadow: none;
  }

  .config-checkbox:focus-visible {
    outline: 2px solid var(--color-primary-600);
    outline-offset: 2px;
  }

  /* 固定定位容器 - 添加顶部圆角 */
  .bottom-input-container {
    position: relative;
    background: color-mix(in srgb, var(--bg-secondary) 88%, transparent);
    padding: 14px 16px 12px;
    border: 1px solid var(--control-border);
    border-radius: var(--radius-dialog);
    box-shadow: var(--shadow-sm);
    backdrop-filter: blur(12px);
    display: flex;
    flex-direction: column;
    gap: 10px;
    max-width: 900px;
    margin: 0 auto;
    transition: border-color var(--motion-fast), box-shadow var(--motion-fast);
    max-height: 48dvh;
    overflow-y: auto;
  }

  .bottom-input-container:focus-within {
    border-color: color-mix(in srgb, var(--accent-primary) 55%, var(--control-border));
  }

  /* 折叠状态 */
  .bottom-input-container.collapsed {
    width: 44px;
    height: 44px;
    padding: 0;
    min-height: 44px;
    min-width: 44px;
    overflow: visible;
    border-radius: var(--radius-control);
  }

  /* 展开按钮（折叠时显示） */
  .expand-btn {
    width: 44px;
    height: 44px;
    background: var(--bg-secondary);
    border: 1px solid var(--border-color);
    border-radius: var(--radius-control);
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
    transition: background var(--motion-fast), color var(--motion-fast), border-color var(--motion-fast);
    position: relative;
    z-index: 10;
    box-shadow: var(--shadow-sm);
  }

  .expand-btn svg {
    width: 20px;
    height: 20px;
    color: var(--text-primary);
  }

  .expand-btn:hover {
    background: var(--bg-tertiary);
  }

  /* 输入内容区域 */
  .input-content {
    width: 100%;
    display: flex;
    flex-direction: column;
    gap: 10px;
    transition: opacity var(--motion-fast), transform var(--motion-fast);
  }

  .input-content.collapsed {
    display: none;
  }

  /* 配置面板 */
  .config-panel {
    background: transparent;
    border-radius: 0;
    padding: 0 2px;
    border: 0;
    animation: slideDown var(--motion-base);
    box-shadow: none;
  }

  .config-panel-header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 16px;
    margin-bottom: 10px;
  }

  .config-panel-header > div {
    display: flex;
    align-items: baseline;
    gap: 8px;
    min-width: 0;
  }

  .config-panel-header strong {
    font-size: 14px;
    color: var(--text-primary);
  }

  .config-panel-header span {
    font-size: 12px;
    color: var(--text-tertiary);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  .config-panel-close {
    width: 32px;
    height: 32px;
    min-width: 32px;
    min-height: 32px;
    padding: 0;
    border: 1px solid var(--control-border);
    border-radius: var(--radius-control);
    background: var(--bg-primary);
    color: var(--text-secondary);
    display: inline-flex;
    align-items: center;
    justify-content: center;
  }

  .config-panel-close svg {
    width: 16px;
    height: 16px;
  }

  @keyframes slideDown {
    from {
      opacity: 0;
      transform: translateY(-8px);
    }
    to {
      opacity: 1;
      transform: translateY(0);
    }
  }

  .config-row {
    display: flex;
    align-items: center;
    gap: 8px;
    flex-wrap: wrap;
  }

  .config-item {
    display: flex;
    align-items: center;
    gap: 8px;
    min-height: 36px;
    padding: 4px 12px 4px 10px;
    border: 1px solid var(--control-border);
    border-radius: var(--radius-pill);
    background: color-mix(in srgb, var(--bg-primary) 70%, transparent);
    cursor: pointer;
    transition: border-color var(--motion-fast), background var(--motion-fast), color var(--motion-fast);
  }

  .config-item.on {
    border-color: color-mix(in srgb, var(--accent-primary) 45%, var(--control-border));
    background: color-mix(in srgb, var(--accent-primary) 12%, var(--bg-primary));
    color: var(--accent-primary);
  }

  .config-item.disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }

  .config-item.disabled .config-checkbox {
    cursor: not-allowed;
  }

  .config-checkbox {
    width: 17px;
    height: 17px;
    cursor: pointer;
    accent-color: var(--color-primary-600);
  }

  .config-checkbox:disabled {
    cursor: not-allowed;
  }

  .config-label {
    font-size: 13px;
    font-weight: 600;
    color: var(--text-primary);
    white-space: nowrap;
  }

  .config-select {
    max-width: 100%;
    padding: 2px 4px;
    border: 0;
    border-radius: 0;
    color: var(--text-primary);
    background: transparent;
    font: inherit;
    font-size: 13px;
  }

  .config-select:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }

  .config-tooltip {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
  }

  /* 输入框包装器 */
  .input-wrapper {
    flex: 1;
    position: relative;
    display: flex;
    flex-direction: column;
    min-height: 46px;
    gap: 8px;
  }

  /* 已添加文件列表 */
  .attached-files {
    display: flex;
    flex-wrap: wrap;
    gap: 8px;
    padding: 8px;
    background: var(--bg-secondary);
    border-radius: var(--radius-control);
    border: 1px solid var(--border-color);
    max-height: 140px;
    overflow-y: auto;
  }

  .chat-input {
    flex: 1;
    width: 100%;
    min-height: 60px;
    max-height: 180px;
    padding: 10px 4px 6px;
    border: 0;
    border-radius: var(--radius-card);
    font-size: 15px;
    font-family: inherit;
    line-height: 1.5;
    outline: none;
    transition: all 150ms ease;
    background: transparent;
    color: var(--text-primary);
    box-shadow: none;
    resize: none;
    overflow-y: auto;
    word-wrap: break-word;
    word-break: break-word;
  }

  .chat-input:focus {
    box-shadow: none;
  }

  .chat-input::placeholder {
    color: var(--text-secondary);
  }

  /* 发送按钮 */
  .send-btn {
    order: 5;
    width: 40px;
    height: 40px;
    background: transparent;
    border: 1px solid var(--text-tertiary);
    border-radius: var(--radius-control);
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
    color: var(--text-tertiary);
    transition: all var(--motion-fast);
    flex-shrink: 0;
    box-shadow: none;
  }

  .send-btn:not(:disabled) {
    background: var(--accent-primary);
    border-color: var(--accent-primary);
    color: #ffffff;
  }

  .send-btn:not(:disabled):hover {
    background: var(--accent-primary-hover);
  }

  .send-btn:disabled {
    background: transparent !important;
    border-color: var(--text-tertiary) !important;
    color: var(--text-tertiary) !important;
    box-shadow: none;
  }

   .send-icon {
     color: currentColor;
     display: inline-flex;
     width: 18px;
     height: 18px;
   }

   .send-icon svg,
   .stop-icon svg {
     width: 100%;
     height: 100%;
  }

  /* 停止按钮 */
  .stop-btn {
    order: 5;
     width: 40px;
     height: 40px;
     background: var(--status-danger);
    border: none;
    border-radius: var(--radius-control);
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
     transition: all var(--motion-fast);
    animation: pulse 2s cubic-bezier(0.4, 0, 0.6, 1) infinite;
    flex-shrink: 0;
  }

  @keyframes pulse {
    0%,
    100% {
      opacity: 1;
    }
    50% {
      opacity: 0.8;
    }
  }

  .stop-btn:hover {
     background: color-mix(in srgb, var(--status-danger) 85%, black);
  }

   .stop-btn .stop-icon {
     color: white;
     display: inline-flex;
     width: 18px;
     height: 18px;
  }

  /* 配置开关按钮 */
  .config-toggle {
    order: 1;
    width: auto;
    min-width: 40px;
    height: 40px;
    padding: 0 10px;
    background: var(--bg-tertiary);
    border: none;
    border-radius: var(--radius-control);
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 6px;
    transition: background var(--motion-fast), color var(--motion-fast);
    z-index: 10;
  }

  .config-toggle-label {
    display: none;
    font-size: 12px;
    font-weight: 600;
    white-space: nowrap;
  }

  .config-toggle svg {
    width: 18px;
    height: 18px;
    color: var(--text-secondary);
  }

  .config-toggle:hover {
    background: var(--bg-tertiary);
  }

  .config-toggle.active {
    background: var(--color-primary-600);
    color: white;
  }

  .config-toggle.active svg {
    color: white;
  }

  /* 文件上传按钮 */
  .upload-btn {
    order: 0;
    width: 40px;
    height: 40px;
    background: var(--bg-tertiary);
    border: none;
    border-radius: var(--radius-pill);
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
    transition: background var(--motion-fast), color var(--motion-fast);
    z-index: 10;
  }

  .upload-btn svg {
    width: 16px;
    height: 16px;
    color: var(--text-secondary);
  }

  .upload-btn:hover {
    background: var(--bg-tertiary);
  }

  .hidden-file-input {
    display: none;
  }

  /* 折叠按钮 */
  .collapse-btn {
    order: 2;
    width: 40px;
    height: 40px;
    background: var(--bg-tertiary);
    border: none;
    border-radius: var(--radius-control);
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
    transition: background var(--motion-fast), color var(--motion-fast);
    z-index: 10;
  }

  .collapse-btn svg {
    width: 16px;
    height: 16px;
    color: var(--text-secondary);
  }

  .collapse-btn:hover {
    background: var(--bg-tertiary);
  }

  .composer-actions {
    display: flex;
    align-items: center;
    gap: 6px;
    border-top: 1px solid var(--border-color);
    padding-top: 8px;
  }

  .composer-actions > button {
    flex-shrink: 0;
  }

  .composer-summary {
    order: 3;
    flex: 1;
    min-width: 0;
    padding-inline: 6px;
    font-family: "JetBrains Mono", "Fira Code", ui-monospace, monospace;
    font-size: 12px;
    letter-spacing: 0.04em;
    line-height: 1.5;
    color: var(--text-secondary);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  /* 响应式设计 */
  @media (max-width: 1024px) {
    .bottom-input-container {
      max-width: 900px;
    }
  }

  @media (max-width: 768px) {
    .bottom-input-container {
      max-width: 100%;
      padding: 10px;
      border-top-left-radius: var(--radius-dialog);
      border-top-right-radius: var(--radius-dialog);
    }

    .config-panel {
      padding: 10px 12px;
    }

    .config-row {
      gap: 12px;
    }

    .config-label {
      font-size: 12px;
    }

    .chat-input {
      padding: 8px 6px;
      font-size: 16px;
    }

    .composer-summary {
      font-size: 12px;
    }

  }

  @media (max-width: 480px) {
    .bottom-input-container {
      max-width: 100%;
      overflow: visible;
    }

    .config-panel {
      position: absolute;
      right: 8px;
      bottom: calc(100% + 8px);
      left: 8px;
      z-index: 20;
      max-height: 60dvh;
      padding: 12px;
      overflow-y: auto;
      border: 1px solid var(--control-border);
      border-radius: var(--radius-dialog);
      background: var(--bg-primary);
      box-shadow: var(--shadow-md);
    }

    .config-toggle {
      padding-inline: 10px;
    }

    .config-toggle-label {
      display: inline;
    }

    .config-panel-header {
      position: sticky;
      top: 0;
      z-index: 1;
      padding-bottom: 8px;
      background: var(--bg-primary);
    }

    .config-row {
      flex-direction: column;
      align-items: flex-start;
      gap: 8px;
    }

    .config-item {
      width: 100%;
    }

    .config-select {
      margin-left: auto;
      min-height: 36px;
    }

    .composer-summary {
      /* 移动端空间不足，当前模型/联网状态收进配置入口，避免摘要被截断。 */
      display: none;
    }
  }
</style>
