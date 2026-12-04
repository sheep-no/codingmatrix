import { ref, computed } from 'vue'
import { defineStore } from 'pinia'

const SESSION_KEY = 'agent_project_sessions'
const CURRENT_SESSION_KEY = 'agent_current_session_id'
const MAX_HISTORY_ENTRIES = 10
let autoSaveTimer = null

const COMPLETED_STATUSES = new Set(['completed', 'success', 'succeeded', 'done'])
const AGENT_OBJECT_REPR = /^<([\w.]+) object at 0x[0-9a-fA-F]+>$/

export function sanitizeAgentLabel(agent) {
  if (agent == null) return null
  const text = String(agent).trim()
  if (!text) return null
  const match = text.match(AGENT_OBJECT_REPR)
  return match ? match[1].split('.').pop() : text
}

function isCompletedSession(session) {
  const status = String(session?.backendStatus || session?.status || '').toLowerCase()
  return COMPLETED_STATUSES.has(status)
}

export const useAgentSessionStore = defineStore('agentSession', () => {
  // ========== Session State ==========
  const currentSessionId = ref(null)
  const projectPrompt = ref('')
  const sessionHistory = ref([])
  // 进度高水位：阶段是增量出现的，新增 pending 阶段会把平均值拉低，
  // 用高水位保证用户看到的整体进度只增不减。
  const progressHighWater = ref(0)
  // 后端按阶段权重折算的整体进度，连续覆盖文件生成阶段，避免阶段平均值
  // 只能呈现 20/40/60/80 的跳变。
  const backendOverallProgress = ref(0)
  const progressSamples = ref([])
  const pendingDecisions = ref([])
  const decisionHistory = ref([])

  const isGenerating = ref(false)
  const workflowStages = ref([])
  const currentPhase = ref('initializing')
  const currentStep = ref(0)
  const totalSteps = ref(0)
  const startTime = ref(null)
  const roles = ref(['architect', 'frontend', 'backend', 'reviewer', 'fallback'])
  const modelAssignments = ref({})
  const modelConfigVersion = ref('')
  const modelContextRevision = ref(null)
  const currentModel = ref(null)
  const currentAgent = ref(null)
  const fallbackHistory = ref([])
  const recoveryAttempts = ref([])

  // ========== Computed ==========
  const sessionId = computed(() => currentSessionId.value)
  function aggregateProgress() {
    const stages = workflowStages.value
    if (stages.length === 0) return 0
    const total = stages.reduce((sum, stage) => {
      const value = stage.status === 'completed' ? 100 : (Number(stage.progress) || 0)
      return sum + value
    }, 0)
    return total / stages.length
  }
  const overallProgress = computed(() => {
    return Math.max(
      progressHighWater.value,
      aggregateProgress(),
      backendOverallProgress.value
    )
  })

  // ========== Session Methods ==========
  function loadSessionHistory() {
    try {
      const saved = localStorage.getItem(SESSION_KEY)
      if (saved) sessionHistory.value = JSON.parse(saved)
    } catch (e) {
      console.error('Failed to load session history:', e)
      sessionHistory.value = []
    }
  }

  function loadCurrentSessionId() {
    try {
      const saved = localStorage.getItem(CURRENT_SESSION_KEY)
      if (saved) currentSessionId.value = saved
    } catch (e) {
      console.error('Failed to load current session id:', e)
    }
  }

  function _persistCurrentSessionId() {
    try {
      if (currentSessionId.value) {
        localStorage.setItem(CURRENT_SESSION_KEY, currentSessionId.value)
      } else {
        localStorage.removeItem(CURRENT_SESSION_KEY)
      }
    } catch (e) {
      console.error('Failed to persist current session id:', e)
    }
  }

  function _saveSessionHistory() {
    try {
      localStorage.setItem(SESSION_KEY, JSON.stringify(sessionHistory.value))
    } catch (e) {
      console.error('Failed to save session history:', e)
    }
  }

  function createNewSession(snapshot = {}) {
    const persistedSnapshot = Object.fromEntries(
      Object.entries(snapshot).filter(([key]) => !key.startsWith('_'))
    )
    const newId = Date.now().toString()
    const newSession = {
      id: newId,
      prompt: projectPrompt.value || '',
      timestamp: Date.now(),
      filesCount: 0, files: [], logs: [], thinking: [], steps: [],
      workflowStages: [], pendingDecisions: [], decisionHistory: [],
      currentPhase: '', currentStep: 0, totalSteps: 0,
      startTime: null, modelAssignments: {}, modelConfigVersion: '', modelContextRevision: null,
      currentModel: null, currentAgent: null, fallbackHistory: [], recoveryAttempts: [],
      ...persistedSnapshot
    }
    sessionHistory.value = [newSession, ...sessionHistory.value].slice(0, MAX_HISTORY_ENTRIES)
    _saveSessionHistory()
    currentSessionId.value = newId
    _persistCurrentSessionId()
    return newId
  }

  function deleteSession(id) {
    sessionHistory.value = sessionHistory.value.filter(s => s.id !== id)
    _saveSessionHistory()
    if (currentSessionId.value === id) {
      currentSessionId.value = null
      progressHighWater.value = 0
      _persistCurrentSessionId()
      // 清理被删除会话的状态
      projectPrompt.value = ''
      workflowStages.value = []
      pendingDecisions.value = []
      decisionHistory.value = []
      currentPhase.value = ''
      currentStep.value = 0
      totalSteps.value = 0
      startTime.value = null
      modelAssignments.value = {}
      modelConfigVersion.value = ''
      modelContextRevision.value = null
      currentModel.value = null
      currentAgent.value = null
      fallbackHistory.value = []
      recoveryAttempts.value = []
    }
  }

  function switchSession(id, context = null) {
    const session = sessionHistory.value.find(s => s.id === id)
    if (session) {
      currentSessionId.value = id
      _persistCurrentSessionId()
      projectPrompt.value = session.prompt || ''

      if (context) {
        workflowStages.value = session.workflowStages || []
        // 已完成的历史/远端会话可能没有本地阶段快照（例如刚合并自后端列表），
        // 此时平均值恒为 0，会让用户看到“已完成 初始化 0%”。已完成的会话
        // 直接以 100% 恢复，符合其真实终态。
        const completed = isCompletedSession(session)
        progressHighWater.value = completed ? 100 : aggregateProgress()
        pendingDecisions.value = session.pendingDecisions || []
        decisionHistory.value = session.decisionHistory || []
        currentPhase.value = session.currentPhase
          || (completed ? 'generation_complete' : 'initializing')
        currentStep.value = session.currentStep || 0
        totalSteps.value = session.totalSteps || 0
        startTime.value = session.startTime || null
        modelAssignments.value = session.modelAssignments || {}
        modelConfigVersion.value = session.modelConfigVersion || ''
        modelContextRevision.value = session.modelContextRevision ?? null
        currentModel.value = session.currentModel || null
        currentAgent.value = session.currentAgent || null
        fallbackHistory.value = session.fallbackHistory || []
        recoveryAttempts.value = session.recoveryAttempts || []
        context._generation.workflowStages = workflowStages.value
        context._generation.currentPhase = currentPhase.value
        context._generation.currentStep = currentStep.value
        context._generation.totalSteps = totalSteps.value
        context._generation.startTime = startTime.value
        context._generation.modelAssignments = modelAssignments.value
        context._generation.modelConfigVersion = modelConfigVersion.value
        context._generation.modelContextRevision = modelContextRevision.value
        context._generation.currentModel = currentModel.value
        context._generation.currentAgent = currentAgent.value
        context._generation.fallbackHistory = fallbackHistory.value
        context._generation.recoveryAttempts = recoveryAttempts.value
        context._workspace.pendingDecisions = pendingDecisions.value
        context._workspace.decisionHistory = decisionHistory.value
        context._workspace.logs = session.logs || []
        context._workspace.thinkingMessages = session.thinkingMessages || session.thinking || []
        context._workspace.executionDetails = session.executionDetails || []
        context._workspace.testResults = session.testResults || null
        context._workspace.validationResults = session.validationResults || null
        context._files.generatedFiles = session.generatedFiles || session.files || []
      }
      return true
    }
    return false
  }

  function mergeRemoteSessions(remoteSessions = []) {
    const byId = new Map(sessionHistory.value.map(item => [item.id, item]))
    let changed = false
    for (const remote of remoteSessions) {
      const id = remote?.session_id
      if (!id) continue
      const backendStatus = String(remote.status || '').toLowerCase()
      const createdAtMs = Date.parse(remote.created_at || '') || null
      const completedAtMs = Date.parse(remote.completed_at || '') || null
      const lastActiveMs = Date.parse(remote.updated_at || '') || null
      // 会话耗时只应在终态后固定；last_activity_at 会被置顶/归档改写，
      // 用它减 created_at 会把管理操作也计入耗时。
      const terminalAt = completedAtMs || (COMPLETED_STATUSES.has(backendStatus) ? lastActiveMs : null)
      const durationMs = createdAtMs && terminalAt && terminalAt >= createdAtMs
        ? terminalAt - createdAtMs
        : null
      const timestamp = completedAtMs || lastActiveMs || createdAtMs || Date.now()
      const existing = byId.get(id)
      if (existing) {
        // 本地快照优先，仅补全后端独有的会话元信息，避免覆盖已加载的文件内容。
        if (!existing.outputDir && remote.output_dir) existing.outputDir = remote.output_dir
        existing.remote = existing.remote ?? true
        existing.reconnectable = Boolean(remote.reconnectable)
        existing.backendStatus = backendStatus || existing.backendStatus
        if (completedAtMs) existing.timestamp = completedAtMs
        if (durationMs != null) existing.durationMs = durationMs
        changed = true
        continue
      }
      const entry = {
        id,
        prompt: remote.requirement || '',
        timestamp,
        filesCount: remote.files_generated || 0,
        mode: 'history',
        files: [], logs: [], thinking: [], steps: [],
        workflowStages: [], pendingDecisions: [], decisionHistory: [],
        currentStep: 0, totalSteps: 0, startTime: null,
        modelAssignments: {}, modelConfigVersion: '', modelContextRevision: null,
        currentModel: null, currentAgent: null, fallbackHistory: [], recoveryAttempts: [],
        remote: true,
        outputDir: remote.output_dir || null,
        reconnectable: Boolean(remote.reconnectable),
        backendStatus,
        createdAt: createdAtMs,
        updatedAt: lastActiveMs,
        completedAt: completedAtMs,
        durationMs,
        currentPhase: COMPLETED_STATUSES.has(backendStatus) ? 'generation_complete' : '',
      }
      sessionHistory.value.push(entry)
      byId.set(id, entry)
      changed = true
    }
    if (!changed) return 0
    const sorted = [...sessionHistory.value]
      .sort((a, b) => (b.timestamp || 0) - (a.timestamp || 0))
    const limited = sorted.slice(0, MAX_HISTORY_ENTRIES)
    // 当前会话即使较早也要保留，否则刷新后无法恢复到正在进行的任务。
    const current = sorted.find(item => item.id === currentSessionId.value)
    if (current && !limited.includes(current)) {
      limited[limited.length - 1] = current
    }
    sessionHistory.value = limited
    _saveSessionHistory()
    return remoteSessions.length
  }

  function saveSessionState(snapshot = {}) {
    const session = sessionHistory.value.find(item => item.id === currentSessionId.value)
    if (!session) return false
    // 与 createNewSession 一致：下划线前缀是 store 实例引用（_generation 等），
    // 供 switchSession 回写内存态，不能进入 localStorage 持久化
    const persistedSnapshot = Object.fromEntries(
      Object.entries(snapshot).filter(([key]) => !key.startsWith('_'))
    )
    Object.assign(session, {
      ...persistedSnapshot,
      prompt: projectPrompt.value,
      timestamp: Date.now(),
      filesCount: snapshot.generatedFiles?.length || 0
    })
    sessionHistory.value = [session, ...sessionHistory.value.filter(item => item.id !== session.id)]
      .slice(0, MAX_HISTORY_ENTRIES)
    _saveSessionHistory()
    return true
  }

  function restoreSessionState() {
    return sessionHistory.value.find(item => item.id === currentSessionId.value) || null
  }

  function startAutoSave(shouldSave, save) {
    stopAutoSave()
    autoSaveTimer = setInterval(() => {
      if (shouldSave()) save()
    }, 5000)
  }

  function stopAutoSave() {
    if (autoSaveTimer) clearInterval(autoSaveTimer)
    autoSaveTimer = null
  }

  // ========== Generation Methods ==========
  function ensureStage(stageId, name) {
    let stage = workflowStages.value.find(s => s.id === stageId)
    if (!stage) {
      stage = { id: stageId, name, status: 'pending', progress: 0, thinking: [], expanded: false }
      workflowStages.value.push(stage)
      totalSteps.value = workflowStages.value.length
      progressHighWater.value = Math.max(progressHighWater.value, aggregateProgress())
    }
    return stage
  }

  function updateStageStatus(stageId, status, progress = null, name) {
    const stage = ensureStage(stageId, name || stageId)
    stage.status = status
    if (progress !== null) {
      const numeric = Number(progress) || 0
      if (status === 'completed') {
        stage.progress = 100
      } else if (status !== 'failed') {
        // 同一阶段内后端可能用不同的 current/total 重新计数，
        // 阶段自身也保持单调，避免 60% 跳回 10%。
        stage.progress = Math.max(Number(stage.progress) || 0, numeric)
      } else {
        stage.progress = numeric
      }
    }
    progressHighWater.value = Math.max(progressHighWater.value, aggregateProgress())
  }

  function recordBackendProgress(value) {
    const numeric = Number(value)
    if (!Number.isFinite(numeric)) return
    const bounded = Math.min(Math.max(numeric, 0), 100)
    backendOverallProgress.value = Math.max(backendOverallProgress.value, bounded)
    const now = Date.now()
    progressSamples.value.push({ t: now, progress: backendOverallProgress.value })
    progressSamples.value = progressSamples.value.filter(
      sample => now - sample.t <= 120000
    ).slice(-60)
  }

  function getBackendEtaSeconds() {
    const samples = progressSamples.value
    if (samples.length < 2) return null
    const first = samples[0]
    const last = samples[samples.length - 1]
    const spanMs = last.t - first.t
    const gained = (last.progress - first.progress) / 100
    if (spanMs < 3000 || gained <= 0.005) return null
    const seconds = ((1 - last.progress / 100) / (gained / (spanMs / 1000)))
    return Number.isFinite(seconds) && seconds > 0 ? seconds : null
  }

  function addThinkingToStage(stageId, message) {
    const stage = workflowStages.value.find(s => s.id === stageId)
    if (stage) {
      if (!stage.thinking) stage.thinking = []
      stage.thinking.push(message)
    }
  }

  function resetStages() {
    workflowStages.value = []
    progressHighWater.value = 0
    backendOverallProgress.value = 0
    progressSamples.value = []
    currentPhase.value = 'initializing'
    currentStep.value = 0
    totalSteps.value = 0
    startTime.value = Date.now()
  }

  function resetState() {
    isGenerating.value = false
    currentModel.value = null
    currentAgent.value = null
    modelContextRevision.value = null
    fallbackHistory.value = []
    recoveryAttempts.value = []
    _buildAssignments()
  }

  function _buildAssignments() {
    const assignments = {}
    for (const role of roles.value) {
      assignments[role] = { model: '', calls: 0, successRate: 100 }
    }
    modelAssignments.value = assignments
  }

  function getModelContextSnapshot() {
    const snapshot = {
      config_version: modelConfigVersion.value,
      roles: Object.fromEntries(
        Object.entries(modelAssignments.value).map(([role, assignment]) => [role, assignment.model || ''])
      ),
      current_model: currentModel.value,
      current_agent: currentAgent.value,
      assignments: Object.fromEntries(
        Object.entries(modelAssignments.value).map(([role, assignment]) => [role, {
          model: assignment.model || '',
          calls: assignment.calls || 0,
          success_rate: assignment.successRate ?? 100
        }])
      ),
      fallback_history: fallbackHistory.value
    }
    snapshot.expected_revision = modelContextRevision.value ?? 0
    return snapshot
  }

  function applyModelContext(context = {}, revision = null) {
    modelContextRevision.value = revision
    modelConfigVersion.value = context.config_version || ''
    currentModel.value = context.current_model || null
    currentAgent.value = sanitizeAgentLabel(context.current_agent)
    fallbackHistory.value = context.fallback_history || []
    if (context.assignments) {
      modelAssignments.value = Object.fromEntries(
        Object.entries(context.assignments).map(([role, assignment]) => [role, {
          model: assignment.model || context.roles?.[role] || '',
          calls: assignment.calls || 0,
          successRate: assignment.success_rate ?? 100
        }])
      )
      roles.value = Object.keys(modelAssignments.value)
    }
  }

  async function fetchRoles() {
    try {
      const { api } = await import('@/utils/api')
      const response = await api.get('/api/v1/models/agent-config')
      const data = response.data || response
      modelConfigVersion.value = data.version || ''
      // v3.0: roles is an object {role: model_id}, keys are role names
      if (data.roles && typeof data.roles === 'object' && !Array.isArray(data.roles)) {
        const roleNames = Object.keys(data.roles)
        if (roleNames.length > 0) {
          roles.value = roleNames
          const existing = modelAssignments.value || {}
          const updated = {}
          for (const role of roleNames) {
            updated[role] = {
              model: existing[role]?.model || data.roles[role] || '',
              calls: existing[role]?.calls || 0,
              successRate: existing[role]?.successRate ?? 100
            }
          }
          modelAssignments.value = updated
        }
      }
    } catch (e) {
      console.warn('Failed to fetch agent roles, using defaults:', e.message)
    }
  }

  function getETA() {
    if (!startTime.value || overallProgress.value === 0) return ''
    const now = Date.now()
    const elapsed = now - startTime.value
    const progress = overallProgress.value / 100
    if (progress >= 1) return '已完成'
    // 优先用最近的整体进度增量估算剩余时间；样本不足时退回全程平均速率。
    const recentEtaSeconds = getBackendEtaSeconds()
    const remaining = recentEtaSeconds != null
      ? recentEtaSeconds * 1000
      : (elapsed / progress) - elapsed
    if (remaining < 60000) return `${Math.ceil(remaining / 1000)}秒`
    if (remaining < 3600000) return `${Math.ceil(remaining / 60000)}分钟`
    return `${Math.ceil(remaining / 3600000)}小时`
  }

  function getOverallProgress() {
    return overallProgress.value
  }

  function resetProgress() {
    progressHighWater.value = 0
  }

  function getPlaceholder(hasFiles) {
    if (hasFiles) {
      return '描述你需要修改或新增的内容，例如：\n\n添加用户权限验证功能...\n优化登录页面UI...\n新增数据导出功能...\n\n或者描述遇到的问题：\n\n用户登录时出现500错误...\n数据保存失败...'
    }
    return '描述你想要生成的项目，例如：\n\n一个带用户登录功能的 Vue 3 + FastAPI 项目...'
  }

  // Initialize
  _buildAssignments()
  loadSessionHistory()
  loadCurrentSessionId()

  return {
    // State
    currentSessionId, projectPrompt, sessionHistory, progressHighWater,
    isGenerating, workflowStages, currentPhase, currentStep, totalSteps, startTime,
    roles, modelAssignments, modelConfigVersion, modelContextRevision, currentModel, currentAgent,
    fallbackHistory, recoveryAttempts,
    // Computed
    sessionId, overallProgress,
    // Session methods
    loadSessionHistory, loadCurrentSessionId, mergeRemoteSessions,
    createNewSession, switchSession, deleteSession,
    saveSessionState, restoreSessionState, startAutoSave, stopAutoSave,
    // Generation methods
    ensureStage, updateStageStatus, addThinkingToStage, recordBackendProgress,
    resetStages, resetState, resetProgress, fetchRoles, getETA, getOverallProgress, getPlaceholder,
    getModelContextSnapshot, applyModelContext, sanitizeAgentLabel
  }
})
