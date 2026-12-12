import { ref, reactive } from 'vue'
import { ElMessage } from 'element-plus'
import { useGithubStore } from '@/stores/github'
import { toGithubRepoName } from '@/utils/api/github'

export function useAgentBackend(projectApi, workspace, files, generation) {
  const { addLog } = workspace
  const githubStore = useGithubStore()

  // State
  const savedProjects = ref([])
  const isLoadingProjects = ref(false)
  const projectsError = ref(null)
  const fileVersions = ref({})
  const backendFileList = ref([])
  const isLoadingBackendFiles = ref(false)
  const backendSnapshots = ref([])
  const isLoadingSnapshots = ref(false)
  const concurrentLimits = ref({})
  const cacheStats = ref({})
  const learningStats = ref({})
  const isLoadingSettings = ref(false)
  const backendPerformanceData = ref(null)
  const backendPerformanceTrends = ref(null)
  const isLoadingPerformance = ref(false)
  const performanceStats = ref({})
  const showSettingsModal = ref(false)
  const showPerformanceModal = ref(false)
  const showLearningModal = ref(false)
  const showVersionHistoryModal = ref(false)
  const showUploadModal = ref(false)
  const showDiffModal = ref(false)
  const userSkills = ref([])
  const workspaceSkills = ref([])
  const selectedDiffFile = ref(null)
  const uploadingZip = ref(false)
  const importProgress = ref({ current: 0, total: 0, currentFile: '' })
  const fileInput = ref(null)
  const settings = ref({
    models: {
      architecture: 'Qwen3-Plus', frontend: 'Qwen3-Coder',
      backend: 'Qwen3-Coder', test: 'Qwen3-Coder', review: 'Qwen3-Plus'
    },
    enableReview: true, enableValidation: true,
    enableErrorRecovery: true, enableMemory: true, specFirst: true,
    crossValidationFallback: false
  })

  const loadSavedProjects = async () => {
    if (isLoadingProjects.value) return
    isLoadingProjects.value = true
    projectsError.value = null
    try {
      const response = await projectApi.listSavedProjects()
      savedProjects.value = response.projects || []
    } catch (error) {
      console.error('加载项目列表失败:', error)
      projectsError.value = '加载项目列表失败'
      ElMessage.error('加载项目列表失败')
    } finally {
      isLoadingProjects.value = false
    }
  }

  const loadAvailableSkills = async () => {
    try {
      const [userResponse, sessions, workspaceResponse] = await Promise.all([
        projectApi.listSkills?.() || [],
        projectApi.listAgentHostSessions?.() || [],
        projectApi.listWorkspaceSkills?.() || []
      ])
      userSkills.value = Array.isArray(userResponse) ? userResponse : userResponse.skills || []
      const latestSession = (sessions || []).find(session => session.control_status !== 'cancelled')
      const builtinSkills = Array.isArray(workspaceResponse)
        ? workspaceResponse
        : workspaceResponse.skills || []
      const hostSkills = latestSession ? Object.values(latestSession.skills || {}) : []
      const byName = new Map()
      for (const skill of [...builtinSkills, ...hostSkills]) {
        const name = skill?.name || skill?.skill
        if (name && !byName.has(name)) byName.set(name, skill)
      }
      workspaceSkills.value = [...byName.values()]
    } catch (error) {
      console.error('加载 Skills 失败:', error)
    }
  }

  const persistImportedFiles = async (importedFiles, projectName) => {
    const payload = (importedFiles || []).map((file) => ({
      path: file.path,
      content: file.content || '',
    })).filter((file) => file.path)
    if (!payload.length) return null
    const result = await projectApi.importProjectFiles({
      files: payload,
      project_name: projectName || undefined,
    })
    if (!result?.project_path) {
      throw new Error('导入未返回项目路径')
    }
    workspace.currentProjectPath = result.project_path
    addLog('success', `项目已写入工作区: ${result.project_path}`)
    return result.project_path
  }

  const saveProjectToBackend = async () => {
    if (files.generatedFiles.length === 0) {
      ElMessage.warning('没有可保存的文件')
      return
    }
    const projectName = `项目_${workspace.formatTime(Date.now())}`
    try {
      const projectData = files.generatedFiles.map(f => ({
        path: f.path, content: f.content, name: f.path.split('/').pop()
      }))
      await projectApi.saveProject(projectName, '由 AI Agent 生成的项目', JSON.stringify(projectData))
      ElMessage.success('项目已保存到数据库')
      addLog('success', `项目已保存: ${projectName}`)
    } catch (error) {
      console.error('保存项目失败:', error)
      ElMessage.error('保存项目失败')
      return
    }
    let githubEnabled = githubStore.useGithub
    if (typeof projectApi.getGithubConfig === 'function') {
      try {
        const cfg = await projectApi.getGithubConfig()
        if (cfg && typeof cfg.use_github === 'boolean') {
          githubEnabled = cfg.use_github
          githubStore.setUseGithub(githubEnabled)
        }
      } catch {
        /* keep local switch */
      }
    }
    if (githubEnabled && typeof projectApi.saveProjectToGithub === 'function') {
      try {
        const filesMap = {}
        for (const file of files.generatedFiles) {
          if (!file?.path || String(file.path).includes('..') || String(file.path).startsWith('/')) continue
          filesMap[file.path] = file.content == null ? '' : String(file.content)
        }
        if (Object.keys(filesMap).length === 0) {
          ElMessage.warning('没有可推送到 GitHub 的文件')
        } else {
          const githubResult = await projectApi.saveProjectToGithub({
            name: toGithubRepoName(`agent-${Date.now()}`),
            description: '由 AI Agent 生成的项目',
            files: filesMap
          })
          const repoUrl = githubResult?.repo_url
          ElMessage.success(repoUrl ? `已推送到 GitHub: ${repoUrl}` : (githubResult?.message || '已保存到 Git'))
          addLog('success', repoUrl ? `GitHub: ${repoUrl}` : 'GitHub 保存完成')
        }
      } catch (error) {
        const detail = error?.response?.data?.detail
        ElMessage.error(typeof detail === 'string' ? detail : (error.message || 'GitHub 保存失败'))
        addLog('error', 'GitHub 保存失败')
      }
    } else if (!githubEnabled) {
      ElMessage.info('未启用 GitHub 保存，可在设置 → GitHub 中打开')
    }
  }

  const downloadProject = async (currentProjectPath) => {
    if (!currentProjectPath) {
      ElMessage.warning('当前没有可下载的项目')
      return false
    }
    try {
      ElMessage.info('正在准备下载...')
      await projectApi.downloadProject(currentProjectPath)
      ElMessage.success('下载已开始')
      return true
    } catch (error) {
      console.error('下载失败:', error)
      ElMessage.error('下载失败，请重试')
      return false
    }
  }

  const deleteFileFromBackend = async (filePath, currentProjectPath) => {
    if (!currentProjectPath) {
      ElMessage.warning('请先选择一个项目')
      return
    }
    try {
      await projectApi.deleteProjectFile({ project_path: currentProjectPath, file_path: filePath })
      const idx = files.generatedFiles.findIndex(f => f.path === filePath)
      if (idx !== -1) files.generatedFiles.splice(idx, 1)
      if (files.selectedFile?.path === filePath) files.selectedFile = null
      ElMessage.success(`文件 ${filePath} 已删除`)
    } catch (error) {
      console.error('删除文件失败:', error)
      ElMessage.error('删除文件失败')
    }
  }

  const loadPerformanceMetrics = async () => {
    isLoadingPerformance.value = true
    try {
      const [metricsResponse, trendsResponse] = await Promise.all([
        projectApi.getPerformanceMetrics(), projectApi.getPerformanceTrends()
      ])
      backendPerformanceData.value = metricsResponse
      backendPerformanceTrends.value = trendsResponse
      return { metrics: metricsResponse, trends: trendsResponse }
    } catch (error) {
      console.error('加载性能数据失败:', error)
      return null
    } finally {
      isLoadingPerformance.value = false
    }
  }

  const openPerformancePanel = async () => {
    showPerformanceModal.value = true
    const data = await loadPerformanceMetrics()
    if (!data) return
    const trends = data.trends.trends || {}
    performanceStats.value = {
      startTime: generation.startTime ? new Date(generation.startTime).toLocaleTimeString() : '未知',
      endTime: new Date().toLocaleTimeString(),
      totalFiles: files.generatedFiles.length,
      totalTokens: files.generatedFiles.reduce((sum, f) => sum + f.content.length, 0),
      avgTokenPerFile: files.generatedFiles.length > 0
        ? Math.round(files.generatedFiles.reduce((sum, f) => sum + f.content.length, 0) / files.generatedFiles.length)
        : 0,
      stageTimings: (generation.workflowStages || []).map(s => ({ name: s.name, status: s.status, progress: s.progress })),
      modelCalls: Object.values(generation.modelAssignments || {}).reduce((sum, m) => sum + m.calls, 0),
      errorCount: (workspace.logs || []).filter(l => l.level === 'error').length,
      successRate: (workspace.logs || []).length > 0
        ? Math.round((((workspace.logs || []).length - (workspace.logs || []).filter(l => l.level === 'error').length) / (workspace.logs || []).length) * 100)
        : 100,
      moduleMetrics: Object.keys(trends).map(moduleName => ({ name: moduleName, ...trends[moduleName] }))
    }
  }

  const loadSnapshots = async (sessionId) => {
    if (!sessionId) { ElMessage.warning('请先启动一个会话'); return }
    isLoadingSnapshots.value = true
    try {
      const response = await projectApi.getSnapshots(sessionId)
      backendSnapshots.value = response.snapshots || []
      return backendSnapshots.value
    } catch (error) {
      console.error('加载快照失败:', error)
      return []
    } finally {
      isLoadingSnapshots.value = false
    }
  }

  const rollbackToSnapshot = async (tag, sessionId) => {
    if (!sessionId) return
    try {
      // 后端签名是 target_tag: str；显式关闭分支删除，避免回滚附带删除分支
      await projectApi.rollbackToSnapshot(sessionId, tag, { deleteBranch: false })
      ElMessage.success(`已回滚到快照 ${tag}`)
      addLog('warning', `回滚到快照: ${tag}`)
      await loadSnapshots(sessionId)
    } catch (error) {
      console.error('回滚失败:', error)
      ElMessage.error('回滚失败')
    }
  }

  const loadBackendSettings = async () => {
    isLoadingSettings.value = true
    try {
      const [limitsResponse, cacheResponse, learningResponse] = await Promise.all([
        projectApi.getRecommendedConcurrentLimits(), projectApi.getCacheStats(), projectApi.getLearningStats()
      ])
      concurrentLimits.value = limitsResponse.recommendations || {}
      cacheStats.value = cacheResponse || {}
      learningStats.value = learningResponse || {}
      return true
    } catch (error) {
      console.error('加载后端设置失败:', error)
      ElMessage.error('加载后端设置失败')
      return false
    } finally {
      isLoadingSettings.value = false
    }
  }

  const clearBackendCache = async () => {
    try {
      await projectApi.clearCache()
      cacheStats.value = {}
      ElMessage.success('缓存已清除')
      await loadBackendSettings()
    } catch (error) {
      console.error('清除缓存失败:', error)
      ElMessage.error('清除缓存失败')
    }
  }

  const exportPerformanceData = async () => {
    try {
      await projectApi.exportPerformance()
      ElMessage.success('性能数据已导出')
    } catch (error) {
      console.error('导出性能数据失败:', error)
      ElMessage.error('导出性能数据失败')
    }
  }

  const saveSettings = () => {
    try {
      localStorage.setItem('agent_settings', JSON.stringify(settings.value))
      showSettingsModal.value = false
      ElMessage.success('设置已保存')
    } catch (error) {
      ElMessage.error('保存设置失败')
    }
  }

  const loadSettings = () => {
    try {
      const saved = localStorage.getItem('agent_settings')
      if (saved) settings.value = { ...settings.value, ...JSON.parse(saved) }
    } catch (error) {
      console.warn('加载设置失败:', error)
    }
  }

  const copySettingsToClipboard = async () => {
    try {
      await navigator.clipboard.writeText(JSON.stringify(settings.value, null, 2))
      ElMessage.success('配置已复制到剪贴板')
    } catch (error) {
      console.error('复制设置失败:', error)
      ElMessage.error('复制失败，请检查浏览器剪贴板权限')
    }
  }

  const openSettingsWithBackend = async () => {
    showSettingsModal.value = true
    await loadBackendSettings()
  }

  const openLearningPanel = async () => {
    showLearningModal.value = true
    try {
      learningStats.value = await projectApi.getLearningStats()
    } catch (error) {
      console.error('加载学习统计失败:', error)
    }
  }

  const fileVersionsKey = (sessionId) => `file_versions_${sessionId || 'local'}`

  const loadFileVersions = (sessionId) => {
    try {
      const parsed = JSON.parse(localStorage.getItem(fileVersionsKey(sessionId)) || '{}')
      fileVersions.value = parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {}
    } catch {
      fileVersions.value = {}
    }
    return fileVersions.value
  }

  // 首次查看文件时写入 v1，让版本历史在用户手动保存前也有可回滚内容。
  const ensureInitialFileVersions = (sessionId, filePath) => {
    const next = { ...loadFileVersions(sessionId) }
    let changed = false
    const generatedFiles = files.generatedFiles?.value ?? files.generatedFiles ?? []
    const targets = filePath ? generatedFiles.filter(file => file.path === filePath) : generatedFiles
    for (const file of targets) {
      if (!file?.path || file.content === undefined || file.content === null) continue
      if (Array.isArray(next[file.path]) && next[file.path].length > 0) continue
      next[file.path] = [{
        content: file.content,
        timestamp: new Date().toISOString(),
        label: 'v1',
        source: 'generated'
      }]
      changed = true
    }
    if (changed) {
      fileVersions.value = next
      try {
        localStorage.setItem(fileVersionsKey(sessionId), JSON.stringify(next))
      } catch (error) {
        console.error('保存初始版本失败:', error)
      }
    }
    return changed
  }

  const openVersionHistoryWithBackend = async (file, sessionId) => {
    if (!sessionId) {
      ElMessage.warning('请先启动会话以启用快照功能')
      return
    }
    if (file && typeof file === 'object') files.selectedFile = file
    loadFileVersions(sessionId)
    ensureInitialFileVersions(sessionId, file?.path)
    await loadSnapshots(sessionId)
    showVersionHistoryModal.value = true
  }

  const analyzeRequirementComplexity = async (prompt) => {
    if (!prompt.trim()) { ElMessage.warning('请输入需求描述'); return }
    try {
      addLog('info', '正在分析需求复杂度...')
      const response = await projectApi.analyzeComplexity(prompt)
      const c = response
      let message = `复杂度级别: ${c.level}\n预估文件数: ${c.estimated_files}\n`
      message += `前端: ${c.has_frontend ? '是' : '否'}\n后端: ${c.has_backend ? '是' : '否'}\n数据库: ${c.has_database ? '是' : '否'}\n`
      if (c.key_technologies) message += `关键技术: ${c.key_technologies.join(', ')}\n`
      if (c.risk_factors) message += `风险因素: ${c.risk_factors.join(', ')}`
      addLog('info', `复杂度分析完成: ${c.level}`)
      ElMessage({ message, type: 'info', duration: 10000, showClose: true })
    } catch (error) {
      console.error('复杂度分析失败:', error)
      ElMessage.error('复杂度分析失败')
    }
  }

  const stopSession = async (sessionId) => {
    if (!sessionId) {
      throw new Error('没有可停止的会话')
    }
    const delays = [0, 200, 400, 800, 1200]
    let lastError
    for (const delay of delays) {
      if (delay) {
        await new Promise(resolve => setTimeout(resolve, delay))
      }
      try {
        await projectApi.stopSession(sessionId)
        addLog('warning', '生成已停止')
        return true
      } catch (error) {
        lastError = error
        if (error?.status !== 404) break
      }
    }
    addLog('error', '停止生成失败')
    throw lastError || new Error('停止生成失败')
  }

  const submitDecision = async (sessionId) => {
    if (!sessionId || !workspace.pendingDecisions || workspace.pendingDecisions.length === 0) return
    try {
      const decisions = {}
      for (const d of workspace.pendingDecisions) {
        decisions[d.id] = (workspace.decisionAnswers && workspace.decisionAnswers[d.id]) || d.default
      }
      await projectApi.submitDecision(sessionId, decisions)
      workspace.pendingDecisions = []
      workspace.decisionAnswers = {}
      addLog('success', '决策已提交，继续生成')
    } catch (error) {
      addLog('error', '提交决策失败')
    }
  }

  return reactive({
    savedProjects, isLoadingProjects, projectsError, fileVersions,
    backendFileList, isLoadingBackendFiles, backendSnapshots, isLoadingSnapshots,
    concurrentLimits, cacheStats, learningStats, isLoadingSettings,
    backendPerformanceData, backendPerformanceTrends, isLoadingPerformance,
    performanceStats, showSettingsModal, showPerformanceModal, showLearningModal,
    showVersionHistoryModal, showUploadModal, showDiffModal, selectedDiffFile,
    userSkills, workspaceSkills,
    uploadingZip, importProgress, fileInput, settings,
    loadSavedProjects, saveProjectToBackend, downloadProject, deleteFileFromBackend,
    persistImportedFiles,
    loadPerformanceMetrics, openPerformancePanel, loadSnapshots, rollbackToSnapshot,
    loadBackendSettings, clearBackendCache, exportPerformanceData,
    saveSettings, loadSettings, copySettingsToClipboard,
    openSettingsWithBackend, openLearningPanel, openVersionHistoryWithBackend,
    loadFileVersions, ensureInitialFileVersions,
    analyzeRequirementComplexity, stopSession, submitDecision, loadAvailableSkills
  })
}
