<template>
  <div class="agent-page">
    <!-- 顶部栏 -->
    <AgentTopBar
      :status="agentStatus"
      :cost-data="workspace.costData"
      :has-files="generatedFiles.length > 0"
      :prompt="projectPrompt || ''"
      @open-upload="backend.showUploadModal = true"
      @open-settings="openSettingsWithBackend"
      @save-project="saveProjectToBackend"
      @open-performance="openPerformancePanel"
      @open-learning="openLearningPanel"
      @analyze-complexity="analyzeRequirementComplexity(projectPrompt)"
      @back="router.push('/')"
      />

    <div class="agent-mobile-toolbar">
      <button ref="sessionsTrigger" class="mobile-toolbar-btn" type="button" aria-label="打开会话列表" @click="openMobilePanel('sessions')">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="18" height="18"><line x1="4" y1="6" x2="20" y2="6"/><line x1="4" y1="12" x2="20" y2="12"/><line x1="4" y1="18" x2="20" y2="18"/></svg>
        <span>会话</span>
      </button>
      <div class="mobile-session-title">
        <span>{{ sessionId ? '当前会话' : '新建项目' }}</span>
        <small v-if="isGenerating">生成中</small>
      </div>
      <button ref="filesTrigger" class="mobile-toolbar-btn" type="button" aria-label="打开文件预览" :disabled="!selectedFile" @click="openMobilePanel('files')">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="18" height="18"><path d="M4 5a2 2 0 0 1 2-2h5l2 3h5a2 2 0 0 1 2 2v11a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V5z"/></svg>
        <span>文件</span>
      </button>
    </div>

    <div class="agent-main">
      <!-- 左侧栏 -->
      <AgentSidebar
        ref="sessionsDrawer"
        :class="{ 'mobile-drawer-open': mobilePanel === 'sessions' }"
        aria-label="会话、项目与文件导航"
        :role="mobilePanel === 'sessions' ? 'dialog' : undefined"
        :aria-modal="mobilePanel === 'sessions' ? 'true' : undefined"
        :tabindex="mobilePanel === 'sessions' ? -1 : undefined"
        :session-id="sessionId"
        :sessions="sessionHistory"
        :has-files="generatedFiles.length > 0"
        :file-count="generatedFiles.length"
        :categories="files.fileCategories"
        :search-query="files.fileSearchQuery"
        :selected-path="selectedFilePath"
        :user-skills="backend.userSkills"
        :workspace-skills="backend.workspaceSkills"
        @new-session="doCreateNewSession"
        @switch-session="doSwitchSession"
        @delete-session="doDeleteSession"
        @update:search-query="files.fileSearchQuery = $event"
        @toggle-category="toggleCategory"
        @select-file="selectFile"
      />

      <!-- 中间工作区 -->
      <div class="agent-center">
        <AgentWorkspace
          :stages="workflowStages"
          :overall-progress="getOverallProgress"
          :eta="getETA"
          :decisions="workspace.pendingDecisions"
          :decision-answers="workspace.decisionAnswers"
          :thinking-messages="workspace.thinkingMessages"
          :execution-steps="workspace.executionDetails"
          :logs="workspace.logs"
          :test-results="workspace.testResults"
          :validation-results="workspace.validationResults"
          :generated-files="generatedFiles"
          :tool-events="workspace.toolEvents"
          :pipeline-mode="workspace.pipelineMode"
          :recent-projects="recentProjects"
          @select-decision="(id, label) => workspace.decisionAnswers[id] = label"
          @select-file="selectFile"
          @use-default="(id) => { const d = workspace.pendingDecisions.find(x => x.id === id); if (d?.default) workspace.decisionAnswers[id] = d.default }"
          @submit-decision="doSubmitDecision"
          @clear-thinking="workspace.thinkingMessages = []"
          @clear-steps="workspace.executionDetails = []"
          @clear-logs="workspace.logs = []"
          @open-project="doSwitchSession"
        />
        <TaskFeedbackPanel
          class="agent-task-feedback"
          :feedback="taskFeedbackState"
          :connection-status="taskFeedbackConnection"
          :visible="hasTaskFeedback"
          :actions="taskFeedbackActions"
          @action="handleTaskFeedbackAction"
        />
        <!-- 底部输入框 -->
        <AgentInputBar
          :prompt="projectPrompt || ''"
          :placeholder-text="getPlaceholder"
          :generating="isGenerating"
          :has-files="generatedFiles.length > 0"
          :dynamic-models="dynamicModels"
          :selected-provider-model="selectedProviderModel"
          @update:prompt="session.projectPrompt = $event"
          @update:selected-provider-model="selectedProviderModel = $event"
          @generate="generateProject"
          @regenerate="regenerateProject"
          @clear="clearAllState"
          @stop="doStopSession"
        />
      </div>

      <!-- 右侧文件预览 -->
      <AgentFilePanel
        ref="filesDrawer"
        :class="{ 'mobile-drawer-open': mobilePanel === 'files' }"
        :role="mobilePanel === 'files' ? 'dialog' : undefined"
        :aria-modal="mobilePanel === 'files' ? 'true' : undefined"
        :tabindex="mobilePanel === 'files' ? -1 : undefined"
        :selected-file="selectedFile"
        :highlighted-code="getHighlightedCode"
        :line-count="getLineCount || 0"
        :file-size="formatFileSize"
        :language="getLanguage"
        :has-diff="hasFileDiff"
        :file-complexity="selectedFile?.complexity || null"
        @show-diff="showFileDiff(selectedFilePath)"
        @save-version="saveFileVersion(selectedFilePath)"
        @version-history="doOpenVersionHistory(selectedFile)"
        @copy="copyFileContent"
        @download="downloadFile(selectedFile)"
        @delete-file="deleteFileFromBackend(selectedFilePath, workspace.currentProjectPath)"
      />
    </div>

    <button v-if="mobilePanel" class="agent-mobile-scrim" type="button" aria-label="关闭面板" @click="closeMobilePanel"></button>

    <!-- Modals -->
    <UploadModal v-model="backend.showUploadModal" @upload="(f) => handleFileSelect(f)" />
    <SettingsModal v-model="backend.showSettingsModal" :settings="backend.settings" :concurrent-limits="backend.concurrentLimits" :cache-stats="backend.cacheStats" :has-agent-key="hasAgentKey" @save="saveSettings" @copy="copySettingsToClipboard" @export="exportPerformanceData" @clear-cache="clearBackendCache" @open-api-key="goToApiKeySettings" @open-model-config="goToModelConfig" @open-github="goToGithubConfig" />
    <LearningModal v-model="backend.showLearningModal" :learning-stats="backend.learningStats" />
    <PerformanceModal v-model="backend.showPerformanceModal" :performance-stats="backend.performanceStats" />
    <VersionHistoryModal v-model="backend.showVersionHistoryModal" :file="selectedFile" :file-versions="backend.fileVersions" :snapshots="backend.backendSnapshots" @restore="(i) => restoreVersion(i)" @view-diff="(i) => viewVersionDiff(i)" @rollback="rollback" />
    <DiffModal v-model="backend.showDiffModal" :diff="backend.selectedDiffFile" />
  </div>
</template>

<script setup>
import { ElMessage, ElMessageBox } from 'element-plus'
import { ref, nextTick, onMounted, onBeforeUnmount, watch, computed } from 'vue'
import { useRouter } from 'vue-router'
import { useApiKeyStore } from '@/stores/apikey'
import { useProviderStore } from '@/stores/providers'
import { useAgentSession } from '@/composables/useAgentSession'
import { useAgentGeneration } from '@/composables/useAgentGeneration'
import { useAgentFiles } from '@/composables/useAgentFiles'
import { useAgentWorkspace } from '@/composables/useAgentWorkspace'
import { useAgentStreaming } from '@/composables/useAgentStreaming'
import { useAgentBackend } from '@/composables/useAgentBackend'
import { useTaskFeedback } from '@/composables/useTaskFeedback'
import { normalizeTaskFeedback } from '@/utils/taskFeedback'

import AgentTopBar from '@/components/agent/AgentTopBar.vue'
import AgentSidebar from '@/components/agent/AgentSidebar.vue'
import AgentWorkspace from '@/components/agent/AgentWorkspace.vue'
import AgentInputBar from '@/components/agent/AgentInputBar.vue'
import AgentFilePanel from '@/components/agent/AgentFilePanel.vue'
import UploadModal from '@/components/agent/modals/UploadModal.vue'
import SettingsModal from '@/components/agent/modals/SettingsModal.vue'
import LearningModal from '@/components/agent/modals/LearningModal.vue'
import PerformanceModal from '@/components/agent/modals/PerformanceModal.vue'
import VersionHistoryModal from '@/components/agent/modals/VersionHistoryModal.vue'
import DiffModal from '@/components/agent/modals/DiffModal.vue'
import TaskFeedbackPanel from '@/components/TaskFeedbackPanel.vue'

const apiKeyStore = useApiKeyStore()
const providerStore = useProviderStore()
const router = useRouter()
const projectApi = window.api || {}
const hasAgentKey = computed(() => Boolean(apiKeyStore.hasSiliconflowKey || apiKeyStore.hasGlmKey))

const selectedProviderModel = ref('')
const projectName = ref('')
const mobilePanel = ref(null)
const sessionsTrigger = ref(null)
const filesTrigger = ref(null)
const sessionsDrawer = ref(null)
const filesDrawer = ref(null)
let mobilePanelTrigger = null

const openMobilePanel = async (panel) => {
  mobilePanelTrigger = panel === 'sessions' ? sessionsTrigger.value : filesTrigger.value
  mobilePanel.value = panel
  await nextTick()
  const drawer = panel === 'sessions' ? sessionsDrawer.value?.$el : filesDrawer.value?.$el
  drawer?.focus()
}

const closeMobilePanel = async () => {
  mobilePanel.value = null
  await nextTick()
  mobilePanelTrigger?.focus()
  mobilePanelTrigger = null
}

const handlePageKeydown = (event) => {
  if (!mobilePanel.value) return
  if (event.key === 'Escape') {
    closeMobilePanel()
    return
  }
  if (event.key !== 'Tab') return
  const drawer = mobilePanel.value === 'sessions' ? sessionsDrawer.value?.$el : filesDrawer.value?.$el
  const focusable = [...(drawer?.querySelectorAll('button:not([disabled]), [href], input:not([disabled]), [tabindex]:not([tabindex="-1"])') || [])]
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

// ========== Composables ==========
const session = useAgentSession()
const generation = useAgentGeneration()
const files = useAgentFiles()
const workspace = useAgentWorkspace({ session, files })
const taskFeedback = useTaskFeedback('agent')
const taskFeedbackState = taskFeedback.feedback
const taskFeedbackConnection = taskFeedback.connectionStatus
const hasTaskFeedback = taskFeedback.hasFeedback
const taskFeedbackActions = computed(() => {
  const status = taskFeedbackState.value.status
  if (status === 'running') return [{ key: 'cancel', label: '停止生成', variant: 'danger' }]
  if (status === 'failed' && /API Key/i.test(taskFeedbackState.value.error || '')) {
    return [{ key: 'configure-key', label: '前往 API Key 管理', variant: 'primary' }]
  }
  if (status === 'paused' && taskFeedbackConnection.value !== 'connected') {
    return [
      { key: 'reconnect', label: '重新连接', variant: 'primary' },
      { key: 'retry', label: '重新生成' }
    ]
  }
  if (status === 'failed' || status === 'paused') return [{ key: 'retry', label: '重新生成', variant: 'primary' }]
  if (status === 'completed' && generatedFiles.value.length) return [{ key: 'download', label: '下载项目', variant: 'primary' }]
  return []
})

function handleTaskFeedbackAction(action) {
  if (action === 'cancel') doStopSession()
  if (action === 'reconnect') streaming.resumeStream()
  if (action === 'retry') regenerateProject()
  if (action === 'download') downloadProject()
  if (action === 'configure-key') goToApiKeySettings()
}
const streaming = useAgentStreaming(projectApi, workspace, files, generation, session, taskFeedback)
const backend = useAgentBackend(projectApi, workspace, files, generation)

const goToApiKeySettings = () => {
  backend.showSettingsModal = false
  router.push('/settings?tab=apikey')
}

const goToModelConfig = () => {
  backend.showSettingsModal = false
  router.push('/settings?tab=agent')
}

const goToGithubConfig = () => {
  backend.showSettingsModal = false
  router.push('/settings?tab=github')
}

// ========== Unwrapped values ==========
const sessionId = computed(() => session.currentSessionId)
const sessionHistory = computed(() => session.sessionHistory)
const recentProjects = computed(() =>
  sessionHistory.value.filter(item => item.id !== session.currentSessionId).slice(0, 3)
)
const projectPrompt = computed(() => session.projectPrompt)
const generatedFiles = computed(() => files.generatedFiles || [])
const isGenerating = computed(() => generation.isGenerating)
const workflowStages = computed(() => generation.workflowStages)
const selectedFile = computed(() => files.selectedFile || null)
const currentSession = computed(() => (
  session.sessionHistory.find(item => item.id === session.currentSessionId) || null
))

const agentStatus = computed(() => {
  if (generation.isGenerating) return 'running'
  const backendStatus = String(currentSession.value?.backendStatus || '').toLowerCase()
  if (backendStatus === 'running') return 'running'
  if (backendStatus === 'failed') return 'failed'
  if (backendStatus === 'completed') return 'completed'
  if (workflowStages.value?.some(s => s.status === 'failed')) return 'failed'
  if (generatedFiles.value.length > 0) return 'completed'
  return 'idle'
})

// ========== Helpers ==========
const getPlaceholder = computed(() => generation.getPlaceholder(generatedFiles.value.length > 0))
const getOverallProgress = computed(() => generation.getOverallProgress())
const getETA = computed(() => generation.getETA())
const highlightedCode = ref('')
const getHighlightedCode = computed(() => highlightedCode.value)

watch(selectedFile, async (newFile) => {
  if (newFile) {
    highlightedCode.value = await files.getHighlightedCode()
  } else {
    highlightedCode.value = ''
  }
}, { immediate: true })

const getLineCount = computed(() => {
  const file = selectedFile.value
  if (!file) return 0
  // 历史会话在点开文件前只有元信息，行数来自列表接口，避免显示 0 行。
  if (file.content === undefined) return file.lineCount ?? 0
  return files.getLineCount(file.content)
})
const formatFileSize = computed(() => {
  const file = selectedFile.value
  if (!file) return ''
  if (file.content === undefined && file.fileSizeHuman) return file.fileSizeHuman
  return files.formatFileSize(file.content)
})
const getLanguage = computed(() => selectedFile.value ? files.getLanguage(selectedFile.value.path) : '')
const hasFileDiff = computed(() => selectedFile.value ? files.hasFileDiff(selectedFile.value.path) : false)
const selectedFilePath = computed(() => selectedFile.value?.path || null)
const dynamicModels = computed(() => providerStore.getAllDynamicModels())

// ========== Actions ==========
const generateProject = () => streaming.streamGenerate(selectedProviderModel.value, projectName.value)
const regenerateProject = async () => {
  if (!session.projectPrompt.trim()) return ElMessage.warning('请输入项目描述')
  files.clearAll()
  workspace.thinkingMessages = []
  workspace.executionDetails = []
  workspace.logs = []
  session.currentSessionId = null
  workspace.currentProjectPath = null
  session.clearSessionState()
  await generateProject()
}
const doStopSession = async () => {
  const hasFiles = generatedFiles.value.length > 0
  let shouldDownload = false
  if (hasFiles) {
    try {
      await ElMessageBox.confirm(
        '会话结束后项目文件将被清理，是否先下载？',
        '结束会话',
        {
          confirmButtonText: '下载并结束',
          cancelButtonText: '直接结束',
          type: 'warning',
          distinguishCancelAndClose: true
        }
      )
      shouldDownload = true
    } catch (action) {
      if (action === 'close') return
    }
  }
  if (shouldDownload) {
    const downloaded = await backend.downloadProject(workspace.currentProjectPath)
    if (!downloaded) {
      ElMessage.error('下载失败，已取消结束会话以保留项目文件')
      return
    }
  }
  try {
    await backend.stopSession(session.currentSessionId)
    generation.isGenerating = false
    taskFeedback.update({ status: 'stopped', stage: '会话已停止', nextAction: '输入新需求后继续' })
    session.currentSessionId = null
  } catch (error) {
    ElMessage.error('停止失败，生成仍在继续')
  }
}
const doSubmitDecision = async () => {
  await backend.submitDecision(session.currentSessionId)
}
const clearAllState = () => {
  files.clearAll()
  workspace.thinkingMessages = []
  workspace.executionDetails = []
  workspace.logs = []
  workspace.toolEvents = []
  workspace.pipelineMode = null
  session.currentSessionId = null
  workspace.currentProjectPath = null
  session.projectPrompt = ''
  session.clearSessionState()
  generation.resetStages()
  generation.resetState()
  taskFeedback.reset()
  ElMessage.success('已清空所有状态')
}

// ========== Session ==========
// 当前内存态的完整会话快照：下划线前缀是各 store 实例引用，
// createNewSession/switchSession 用它回写内存态；持久化侧会过滤掉这些键
const buildSessionSnapshot = () => ({
  _generation: generation,
  _workspace: workspace,
  _files: files,
  workflowStages: generation.workflowStages,
  pendingDecisions: workspace.pendingDecisions,
  decisionHistory: workspace.decisionHistory,
  generatedFiles: files.generatedFiles,
  thinkingMessages: workspace.thinkingMessages,
  executionDetails: workspace.executionDetails,
  logs: workspace.logs,
  testResults: workspace.testResults,
  validationResults: workspace.validationResults,
  currentPhase: generation.currentPhase,
  currentStep: generation.currentStep,
  totalSteps: generation.totalSteps,
  startTime: generation.startTime,
  modelAssignments: generation.modelAssignments,
  modelConfigVersion: generation.modelConfigVersion,
  modelContextRevision: generation.modelContextRevision,
  currentModel: generation.currentModel,
  currentAgent: generation.currentAgent,
  fallbackHistory: generation.fallbackHistory,
  recoveryAttempts: generation.recoveryAttempts
})
const doCreateNewSession = () => {
  if (generation.isGenerating) {
    ElMessage.warning('项目生成期间无法新建会话')
    return false
  }
  return session.createNewSession(buildSessionSnapshot())
}
let routeSessionReady = false
const syncSessionQuery = (id) => {
  if (!router?.currentRoute?.value || typeof router.replace !== 'function') return
  const query = { ...router.currentRoute.value.query }
  if (id) query.session = String(id)
  else delete query.session
  if ((router.currentRoute.value.query.session || '') === (query.session || '')) return
  router.replace({ path: '/agent', query })
}
watch(() => session.currentSessionId, (id) => {
  if (routeSessionReady) syncSessionQuery(id)
}, { flush: 'post' })
let sessionSwitchRequest = 0
const doSwitchSession = async (id) => {
  if (generation.isGenerating) {
    ElMessage.warning('项目生成期间无法切换会话')
    return false
  }
  const requestId = ++sessionSwitchRequest
  const targetSession = session.sessionHistory.find(item => item.id === id)
  // 切走前把旧会话的当前内存态落盘，避免丢掉最后一次 watch 未捕获的变更
  if (session.currentSessionId) {
    session.saveSessionState(buildSessionSnapshot())
  }
  const switched = session.switchSession(id, buildSessionSnapshot())
  if (!switched) return false
  if (targetSession?.remote && targetSession.outputDir && files.generatedFiles.length === 0) {
    await hydrateRemoteSessionFiles(targetSession.outputDir)
  }
  taskFeedback.reset(normalizeTaskFeedback('agent', {}, {
    isGenerating: generation.isGenerating,
    hasFailedStage: generation.workflowStages.some(stage => stage.status === 'failed'),
    hasGeneratedFiles: files.generatedFiles.length > 0,
    currentPhase: generation.currentPhase,
    progress: generation.getOverallProgress(),
    startedAt: generation.startTime,
    elapsedMs: targetSession?.durationMs ?? undefined,
    nextAction: files.generatedFiles.length > 0 ? '预览或下载生成文件' : null
  }))
  await closeMobilePanel()
  workspace.currentModel = generation.currentModel
  workspace.currentAgent = generation.currentAgent
  try {
    const response = await projectApi.getAgentModelContext(id)
    if (requestId !== sessionSwitchRequest || session.currentSessionId !== id) return true
    generation.applyModelContext(response.context, response.revision)
    workspace.currentModel = generation.currentModel
    workspace.currentAgent = generation.currentAgent
  } catch (error) {
    if (requestId === sessionSwitchRequest && session.currentSessionId === id) {
      workspace.addLog('warning', `恢复后端模型上下文失败，使用本地快照：${error.message}`)
    }
  }
  return true
}

const hydrateRemoteSessionFiles = async (projectPath) => {
  if (!projectPath || typeof projectApi.getProjectFiles !== 'function') return
  try {
    const response = await projectApi.getProjectFiles({ project_path: projectPath })
    const remoteFiles = (response?.files || []).map(file => ({
      path: file.path,
      name: file.name,
      fileSize: file.size,
      fileSizeHuman: formatByteSize(file.size),
      lineCount: file.line_count,
      description: '',
      operation: 'create',
      timestamp: Date.parse(file.modified || '') || Date.now(),
    }))
    if (remoteFiles.length === 0) return
    files.generatedFiles = remoteFiles
    workspace.currentProjectPath = projectPath
    workspace.addLog('info', `已载入历史项目的 ${remoteFiles.length} 个文件`)
  } catch (error) {
    workspace.addLog('warning', `载入历史项目文件失败：${error.message}`)
  }
}

const loadRemoteSessions = async () => {
  if (typeof projectApi.listSessions !== 'function') return
  try {
    const response = await projectApi.listSessions()
    const remoteSessions = response?.sessions || []
    if (remoteSessions.length === 0) return
    session.mergeRemoteSessions(remoteSessions)
  } catch (error) {
    console.warn('加载会话历史失败:', error)
  }
}

// 刷新页面后恢复上次正在进行的会话：内存态从 localStorage 快照回填，
// 若后端任务仍在运行则给出「重新连接」入口。
const restorePersistedSession = async () => {
  const id = session.currentSessionId
  if (!id) return
  const entry = session.sessionHistory.find(item => item.id === id)
  if (!entry) {
    // 仅在历史已加载且确实找不到该会话时才清理悬空引用；
    // 历史为空可能只是尚未加载，直接清空会丢掉可恢复的当前会话。
    if (session.sessionHistory.length > 0) session.currentSessionId = null
    return
  }
  if (session.switchSession(id, buildSessionSnapshot())) {
    workspace.currentProjectPath = entry.outputDir || workspace.currentProjectPath
    if (entry.remote && entry.outputDir && files.generatedFiles.length === 0) {
      await hydrateRemoteSessionFiles(entry.outputDir)
    }
    taskFeedback.reset(normalizeTaskFeedback('agent', {}, {
      isGenerating: generation.isGenerating,
      hasFailedStage: generation.workflowStages.some(stage => stage.status === 'failed'),
      hasGeneratedFiles: files.generatedFiles.length > 0,
      currentPhase: generation.currentPhase,
      progress: generation.getOverallProgress(),
      startedAt: generation.startTime,
      elapsedMs: entry.durationMs ?? undefined,
      nextAction: files.generatedFiles.length > 0 ? '预览或下载生成文件' : null
    }))
  }
  if (entry.reconnectable && !generation.isGenerating) {
    taskFeedback.markDisconnected('检测到上次任务仍在后台运行，可重新连接继续接收进度')
  }
}

const formatByteSize = (bytes) => {
  const value = Number(bytes) || 0
  if (value < 1024) return `${value} B`
  if (value < 1024 * 1024) return `${(value / 1024).toFixed(1)} KB`
  return `${(value / 1024 / 1024).toFixed(1)} MB`
}
const doDeleteSession = async (id) => {
  if (generation.isGenerating) {
    ElMessage.warning('项目生成期间无法删除项目')
    return false
  }
  const deletingCurrentProject = session.currentSessionId === id
  try {
    await ElMessageBox.confirm(
      '删除后，项目文件和相关记录会立即清理，且无法恢复。确认永久删除该项目？',
      '永久删除项目',
      {
        confirmButtonText: '永久删除',
        cancelButtonText: '取消',
        type: 'warning',
        confirmButtonClass: 'el-button--danger'
      }
    )
    const deleteProject = projectApi.permanentlyDeleteProject || projectApi.reclaimProject
    if (typeof deleteProject === 'function') {
      await deleteProject(id)
    }
  } catch (error) {
    if (error === 'cancel' || error === 'close') return false
    if (error.status !== 404) {
      ElMessage.error(error.message || '删除项目失败')
      return false
    }
  }
  session.deleteSession(id)
  if (deletingCurrentProject) {
    files.clearAll()
    workspace.logs = []
    workspace.thinkingMessages = []
    workspace.executionDetails = []
    workspace.currentProjectPath = null
    taskFeedback.reset()
  }
  ElMessage.success('项目已永久删除')
  return true
}

// ========== File Operations ==========
const showFileDiff = (p) => workspace.showFileDiff(
  files.fileDiffs,
  p,
  (value) => { backend.showDiffModal = value },
  (value) => { backend.selectedDiffFile = value },
)
const saveFileVersion = (p) => workspace.saveFileVersion(p, backend.fileVersions, session.currentSessionId)
const restoreVersion = (i) => workspace.restoreVersion(
  files.selectedFile?.path, i, backend.fileVersions,
  session.currentSessionId, files.generatedFiles, files.selectedFile,
  (value) => { backend.showVersionHistoryModal = value },
)
const viewVersionDiff = (i) => workspace.viewVersionDiff(
  files.selectedFile?.path, i, backend.fileVersions,
  files.generatedFiles,
  (value) => { backend.showDiffModal = value },
  (value) => { backend.selectedDiffFile = value },
  (value) => { backend.showVersionHistoryModal = value },
)
const copyFileContent = () => workspace.copyFileContent()
const downloadFile = (f) => workspace.downloadFile(f)
const deleteFileFromBackend = (filePath) => backend.deleteFileFromBackend(filePath, workspace.currentProjectPath)
const downloadProject = () => backend.downloadProject(workspace.currentProjectPath)
const toggleCategory = (category) => files.toggleCategory(category)
const selectFile = async (file) => {
  const resolved = files.selectFile(file)
  const target = files.selectedFile
  // 历史会话的文件只带元信息，首次点开时按需拉取内容。
  if (
    target &&
    target.content === undefined &&
    workspace.currentProjectPath &&
    typeof projectApi.readProjectFile === 'function'
  ) {
    try {
      const response = await projectApi.readProjectFile({
        project_path: workspace.currentProjectPath,
        file_path: target.path,
      })
      const index = files.generatedFiles.findIndex(item => item.path === target.path)
      const hydrated = { ...target, content: response?.content ?? '', mimeType: response?.mime_type }
      if (index >= 0) files.generatedFiles.splice(index, 1, hydrated)
      files.selectedFile = hydrated
      backend.ensureInitialFileVersions(session.currentSessionId, target.path)
    } catch (error) {
      workspace.addLog('warning', `读取文件内容失败：${error.message}`)
    }
    return
  }
  if (target?.path) backend.ensureInitialFileVersions(session.currentSessionId, target.path)
  return resolved
}

// ========== Modal Actions ==========
const openSettingsWithBackend = () => backend.openSettingsWithBackend()
const openLearningPanel = () => backend.openLearningPanel()
const openPerformancePanel = () => backend.openPerformancePanel()
const analyzeRequirementComplexity = (p) => backend.analyzeRequirementComplexity(p)
const doOpenVersionHistory = (f) => backend.openVersionHistoryWithBackend(f, session.currentSessionId)
const saveProjectToBackend = () => backend.saveProjectToBackend()
const handleFileSelect = (f) => workspace.handleFileSelect(f, backend)
const saveSettings = (localSettings) => {
  backend.settings = localSettings
  backend.saveSettings()
}
const copySettingsToClipboard = () => {
  backend.copySettingsToClipboard()
}
const exportPerformanceData = () => backend.exportPerformanceData()
const clearBackendCache = () => backend.clearBackendCache()
const rollback = (tag) => backend.rollbackToSnapshot(tag, session.currentSessionId)

// ========== Auto-save ==========
watch([() => files.generatedFiles?.length, () => session.currentSessionId, () => generation.workflowStages?.length], () => {
  if (session.currentSessionId) {
    session.saveSessionState(buildSessionSnapshot())
  }
}, { deep: true })

onMounted(() => {
  const currentRoute = router?.currentRoute?.value
  const notice = currentRoute?.query?.notice
  if (notice) {
    const noticeText = {
      projects: '「项目」入口已合并到智能体工作台，这里可以查看和管理项目。',
      'project-generate': '「项目生成」入口已合并到智能体工作台，直接描述需求即可开始。',
      'code-review': '「代码审查」入口已合并到智能体工作台，可在会话中发起审查任务。'
    }[notice]
    if (noticeText) ElMessage.info(noticeText)
    const { notice: _notice, ...restQuery } = currentRoute.query
    router.replace({ path: currentRoute.path, query: restQuery })
  }
  window.addEventListener('keydown', handlePageKeydown)
  apiKeyStore.loadFromStorage()
  // 冷启动时本地缓存可能为空，主动同步一次 Key 状态，避免发送守卫误判。
  apiKeyStore.ensureKeysLoaded?.()
  providerStore.loadFromStorage()
  providerStore.listProviders().catch((error) => {
    console.error('加载供应商列表失败:', error)
    ElMessage.error('加载供应商列表失败')
  })
  session.loadSessionHistory()
  loadRemoteSessions().then(async () => {
    await restorePersistedSession()
    const requestedSession = String(currentRoute?.query?.session || '')
    if (requestedSession && requestedSession !== session.currentSessionId) {
      await doSwitchSession(requestedSession)
    }
    routeSessionReady = true
    syncSessionQuery(session.currentSessionId)
  })
  backend.loadSettings()
  session.startAutoSave(
    () => (files.generatedFiles?.length || 0) > 0 || workspace.logs.length > 0,
    () => session.saveSessionState(buildSessionSnapshot())
  )
  backend.loadBackendSettings()
  backend.loadAvailableSkills()
})
onBeforeUnmount(() => {
  window.removeEventListener('keydown', handlePageKeydown)
  session.stopAutoSave()
})
</script>
