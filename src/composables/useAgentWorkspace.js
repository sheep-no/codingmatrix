import { ref, nextTick, reactive } from 'vue'
import { ElMessage } from 'element-plus'
import JSZip from 'jszip'

// Composables are shared with reactive() callers where refs are auto-unwrapped,
// so file-version helpers must accept either a ref or a plain value.
function unwrapRef(value) {
  return value && typeof value === 'object' && 'value' in value ? value.value : value
}

function assignValue(target, value) {
  if (typeof target === 'function') {
    target(value)
  } else if (target && typeof target === 'object' && 'value' in target) {
    target.value = value
  }
}

export function useAgentWorkspace({
  session, files
}) {
  const logs = ref([])
  const executionDetails = ref([])
  const thinkingMessages = ref([])
  const pendingDecisions = ref([])
  const decisionAnswers = ref({})
  const decisionHistory = ref([])
  const logsContainer = ref(null)
  const toolEvents = ref([])
  const pipelineMode = ref(null)
  const currentAgent = ref(null)
  const currentModel = ref(null)
  const currentProjectPath = ref(null)
  
  // 新增：测试结果、验证结果、成本数据、性能指标
  const testResults = ref(null)
  const validationResults = ref(null)
  const costData = ref({
    totalTokens: 0,
    promptTokens: 0,
    completionTokens: 0,
    totalCostUsd: 0,
    tokensPerSecond: 0,
    modelCosts: {},
    modelTokens: {}
  })
  const performanceMetrics = ref({
    generationSpeed: 0,
    filesPerMinute: 0,
    avgFileTime: 0,
    totalDuration: 0,
    llmCalls: 0,
    retryCount: 0
  })

  const addLog = (level, message) => {
    logs.value.push({ level, message, timestamp: new Date().toISOString() })
    nextTick(() => {
      if (logsContainer.value) {
        logsContainer.value.scrollTop = logsContainer.value.scrollHeight
      }
    })
  }

  const addDetail = (category, description) => {
    executionDetails.value.push({
      category, description, timestamp: new Date().toISOString()
    })
  }

  const showFileDiff = (fileDiffs, filePath, showDiffModal, selectedDiffFile) => {
    const diffs = unwrapRef(fileDiffs)
    const diff = Array.isArray(diffs) ? diffs.find(d => d.path === filePath) : null
    if (diff) {
      assignValue(selectedDiffFile, diff)
      assignValue(showDiffModal, true)
    } else {
      ElMessage.info('该文件没有变更记录')
    }
  }

  const hasFileDiff = (fileDiffs, filePath) => {
    const diffs = unwrapRef(fileDiffs)
    return Array.isArray(diffs) && diffs.some(d => d.path === filePath)
  }

  const handleFileSelect = async (file, importing) => {
    if (!file) return
    await importZipFile(file, importing)
  }

  const importZipFile = async (file, importing) => {
    const progress = { current: 0, total: 0, currentFile: '' }
    importing.uploadingZip = true
    importing.importProgress = progress
    try {
      const zip = await JSZip.loadAsync(file)
      const entries = Object.keys(zip.files)
      const projectFiles = entries.filter(e => !e.endsWith('/'))
      progress.total = projectFiles.length
      const importedFiles = []
      for (const entry of projectFiles) {
        progress.currentFile = entry
        progress.current++
        const content = await zip.files[entry].async('string')
        importedFiles.push({ path: entry, content, name: entry.split('/').pop() })
      }
      assignValue(files.generatedFiles, importedFiles)
      assignValue(files.fileDiffs, importedFiles.map(f => ({
        path: f.path, oldContent: '', newContent: f.content, operation: 'create'
      })))
      importing.showUploadModal = false
      if (!session.currentSessionId) {
        session.createNewSession({})
      }
      if (typeof importing.persistImportedFiles === 'function') {
        try {
          const zipName = String(file.name || '').replace(/\.zip$/i, '')
          await importing.persistImportedFiles(importedFiles, zipName)
        } catch (persistError) {
          console.error('导入项目落地失败:', persistError)
          ElMessage.error(`文件已导入，但未能写入工作区: ${persistError.message || persistError}`)
          return
        }
      }
      ElMessage.success(`成功导入 ${projectFiles.length} 个文件`)
      addLog('success', `导入项目: ${file.name} (${projectFiles.length} 个文件)`)
    } catch (error) {
      console.error('ZIP 导入失败:', error)
      ElMessage.error(`导入失败：${error.message}`)
    } finally {
      importing.uploadingZip = false
      importing.importProgress = { current: 0, total: 0, currentFile: '' }
    }
  }

  const downloadFile = (file) => {
    if (!file) return
    try {
      const filename = String(file.path || file.name || 'file').split('/').pop() || 'file'
      const blob = new Blob([file.content ?? ''], { type: 'text/plain;charset=utf-8' })
      const url = URL.createObjectURL(blob)
      const link = document.createElement('a')
      link.href = url
      link.download = filename
      document.body.appendChild(link)
      link.click()
      document.body.removeChild(link)
      URL.revokeObjectURL(url)
      ElMessage.success(`文件 ${filename} 已保存`)
    } catch (error) {
      ElMessage.error('保存文件失败')
    }
  }

  const copyFileContent = async () => {
    const file = unwrapRef(files.selectedFile)
    if (!file) return
    try {
      await navigator.clipboard.writeText(file.content ?? '')
      ElMessage.success('已复制到剪贴板')
    } catch (error) {
      console.error('复制文件内容失败:', error)
      ElMessage.error('复制失败，请手动选择内容复制')
    }
  }

  const saveFileVersion = (filePath, fileVersions, currentSessionId) => {
    if (!filePath) return
    const versions = unwrapRef(fileVersions)
    if (!versions || typeof versions !== 'object') return
    const generatedFiles = unwrapRef(files.generatedFiles)
    if (!Array.isArray(generatedFiles)) return
    const file = generatedFiles.find(f => f.path === filePath)
    if (!file) return
    if (!versions[filePath]) versions[filePath] = []
    versions[filePath].push({
      content: file.content,
      timestamp: new Date().toISOString(),
      label: `v${versions[filePath].length + 1}`
    })
    try {
      localStorage.setItem(`file_versions_${unwrapRef(currentSessionId) || 'local'}`, JSON.stringify(versions))
    } catch (error) {
      console.error('保存版本历史失败:', error)
      ElMessage.error('保存版本失败')
      return
    }
    ElMessage.success('已保存当前版本')
  }

  const restoreVersion = (filePath, versionIndex, fileVersions, currentSessionId, filesArr, selectedFile, showVersionHistoryModal) => {
    const versionMap = unwrapRef(fileVersions)
    const generatedFiles = unwrapRef(filesArr)
    const currentFileRef = unwrapRef(selectedFile)
    if (!versionMap || !Array.isArray(generatedFiles) || !filePath) return
    const versions = versionMap[filePath]
    if (!versions || !versions[versionIndex]) return
    const fileIndex = generatedFiles.findIndex(f => f.path === filePath)
    if (fileIndex === -1) return
    const currentContent = generatedFiles[fileIndex].content
    if (!versionMap[filePath]) versionMap[filePath] = []
    versionMap[filePath].push({
      content: currentContent,
      timestamp: new Date().toISOString(),
      label: `v${versionMap[filePath].length + 1}`
    })
    generatedFiles[fileIndex].content = versions[versionIndex].content
    if (currentFileRef?.path === filePath) {
      currentFileRef.content = versions[versionIndex].content
    }
    try {
      localStorage.setItem(`file_versions_${unwrapRef(currentSessionId) || 'local'}`, JSON.stringify(versionMap))
    } catch (error) {
      console.error('保存版本历史失败:', error)
    }
    assignValue(showVersionHistoryModal, false)
    ElMessage.success('已恢复版本')
  }

  const viewVersionDiff = (filePath, versionIndex, fileVersions, filesArr, showDiffModal, selectedDiffFile, showVersionHistoryModal) => {
    const versionMap = unwrapRef(fileVersions)
    const generatedFiles = unwrapRef(filesArr)
    if (!versionMap || !Array.isArray(generatedFiles)) return
    const versions = versionMap[filePath]
    if (!versions || !versions[versionIndex]) return
    const currentFile = generatedFiles.find(f => f.path === filePath)
    if (!currentFile) return
    assignValue(selectedDiffFile, {
      path: filePath,
      oldContent: versions[versionIndex].content,
      newContent: currentFile.content,
      operation: 'update'
    })
    assignValue(showDiffModal, true)
    assignValue(showVersionHistoryModal, false)
  }

  const formatTime = (timestamp) => {
    if (!timestamp) return ''
    const date = new Date(timestamp)
    const diff = Date.now() - date.getTime()
    if (diff < 60000) return '刚刚'
    if (diff < 3600000) return `${Math.floor(diff / 60000)} 分钟前`
    if (diff < 86400000) return `${Math.floor(diff / 3600000)} 小时前`
    return date.toLocaleDateString()
  }

  const formatLogTime = (timestamp) => {
    const date = new Date(timestamp)
    return date.toLocaleTimeString()
  }

  return reactive({
    logs, executionDetails, thinkingMessages, pendingDecisions,
    decisionAnswers, decisionHistory, logsContainer,
    toolEvents,
    pipelineMode,
    currentAgent, currentModel, currentProjectPath,
    testResults, validationResults, costData, performanceMetrics,
    addLog, addDetail, showFileDiff, hasFileDiff,
    handleFileSelect, importZipFile, downloadFile, copyFileContent,
    saveFileVersion, restoreVersion, viewVersionDiff,
    formatTime, formatLogTime
  })
}
