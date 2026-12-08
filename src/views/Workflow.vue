<template>
  <div class="workflow-page">
    <header class="page-header">
      <button class="back-btn" type="button" aria-label="返回首页" @click="goBack">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M19 12H5M12 19l-7-7 7-7"/>
        </svg>
        返回
      </button>
      <div class="header-title">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M12 2v4M12 18v4M4.93 4.93l2.83 2.83M16.24 16.24l2.83 2.83M2 12h4M18 12h4M4.93 19.07l2.83-2.83M16.24 7.76l2.83-2.83"/>
        </svg>
         <h1>AI 工作流编排</h1>
      </div>
      <div class="header-actions">
        <input ref="importInput" type="file" accept=".json" hidden @change="importWorkflow" />
         <button class="export-btn" type="button" @click="importInput?.click()">导入</button>
         <button class="export-btn" type="button" :disabled="!workflowNodes.length" @click="exportWorkflow">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="16" height="16">
            <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/>
            <polyline points="7 10 12 15 17 10"/>
            <line x1="12" y1="15" x2="12" y2="3"/>
          </svg>
          导出
        </button>
      </div>
    </header>

    <div class="page-content">
      <aside class="config-panel">
        <div class="form-group">
          <label for="workflow-prompt">自然语言描述</label>
          <textarea
            id="workflow-prompt"
            v-model="prompt"
            placeholder="描述你想要实现的功能，AI 将自动生成工作流..."
            rows="6"
            :disabled="executing"
          ></textarea>
        </div>

        <button
          class="execute-btn"
          :disabled="!canExecute || executing"
          @click="handleExecute"
        >
          <span v-if="executing" class="loading-spinner"></span>
          {{ executing ? '执行中...' : '执行工作流' }}
        </button>

        <TaskFeedbackPanel
          :feedback="taskFeedbackState"
          :connection-status="taskFeedbackConnection"
          :visible="hasTaskFeedback"
          :actions="taskFeedbackActions"
          @action="handleTaskFeedbackAction"
        />

        <div v-if="workflowNodes.length" class="node-list">
          <h4>工作流节点</h4>
           <article
            v-for="(node, index) in workflowNodes"
            :key="node.id || index"
            class="node-item"
             :aria-label="`节点 ${index + 1}：${node.name}`"
           >
             <div class="node-header">
               <span class="node-type">{{ workflowNodeTypeLabel(node.type) }}</span>
               <span class="node-name">{{ node.name }}</span>
               <span class="node-status" :class="workflowNodeStatusClass(node)">
                 {{ workflowNodeStatusLabel(node) }}
               </span>
             </div>
             <p class="node-desc">{{ node.description || workflowNodeStatusLabel(node) }}</p>
             <p v-if="node.error" class="node-error">{{ node.error }}</p>
           </article>
        </div>
        <div v-if="history.length" class="history-list">
          <h4>最近工作流</h4>
           <button v-for="item in history" :key="item.workflow_id" type="button" class="history-item" @click="loadHistory(item.workflow_id)">
            {{ item.workflow_id }} · {{ workflowStatusLabel(effectiveWorkflowStatus(item)) }}
          </button>
        </div>
      </aside>

      <main class="preview-panel">
        <div v-if="!workflowNodes.length" class="preview-placeholder">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
            <path d="M12 2v4M12 18v4M4.93 4.93l2.83 2.83M16.24 16.24l2.83 2.83M2 12h4M18 12h4M4.93 19.07l2.83-2.83M16.24 7.76l2.83-2.83"/>
          </svg>
          <template v-if="executing">
            <p class="placeholder-running">正在拆解需求，生成工作流节点...</p>
            <p class="placeholder-hint">节点会在拆解完成后出现在画布上</p>
          </template>
          <p v-else>输入需求后点击执行，AI 将自动生成工作流</p>
        </div>

        <div v-else class="workflow-canvas">
           <article
            v-for="(node, index) in workflowNodes"
            :key="node.id || index"
            class="canvas-node"
             :aria-label="`画布节点 ${index + 1}：${node.name}`"
           >
            <div class="node-badge">{{ workflowNodeTypeLabel(node.type) }}</div>
            <h3>{{ node.name }}</h3>
            <p>{{ node.description }}</p>
             <span class="canvas-node-status" :class="workflowNodeStatusClass(node)">
               {{ workflowNodeStatusLabel(node) }}
             </span>
             <p v-if="node.error" class="node-error">{{ node.error }}</p>
             <div v-if="node.output || node.result" class="node-output">
               <pre>{{ formatNodeOutput(node) }}</pre>
            </div>
           </article>
         </div>
      </main>
    </div>
  </div>
</template>

<script setup>
import { ref, computed, onMounted } from 'vue'
import { useRouter } from 'vue-router'
import { ElMessage, ElMessageBox } from 'element-plus'
import { api } from '@/utils/api/index'
import { consumeJsonStream } from '@/utils/streamParser'
import { useTaskFeedback } from '@/composables/useTaskFeedback'
import TaskFeedbackPanel from '@/components/TaskFeedbackPanel.vue'

const router = useRouter()
const prompt = ref('')
const executing = ref(false)
const workflowNodes = ref([])
const sessionId = ref(null)
const workflowId = ref(null)
const history = ref([])
const importInput = ref(null)
const taskFeedback = useTaskFeedback('workflow')
const taskFeedbackState = taskFeedback.feedback
const taskFeedbackConnection = taskFeedback.connectionStatus
const hasTaskFeedback = taskFeedback.hasFeedback
const taskFeedbackActions = computed(() => {
  const status = taskFeedbackState.value.status
  if (status === 'running') return [{ key: 'cancel', label: '取消执行', variant: 'danger' }]
  if (status === 'failed' || status === 'paused') return [{ key: 'retry', label: '重新执行', variant: 'primary' }]
  if (status === 'completed') return [{ key: 'export', label: '导出工作流', variant: 'primary' }]
  return []
})
let abortController = null

const canExecute = computed(() => prompt.value.trim().length > 0)

function goBack() {
  router.push('/')
}

function workflowStatusLabel(status) {
  return ({
    failed: '失败',
    completed: '完成',
    imported: '已导入',
    running: '执行中',
    pending: '等待中',
    deleted: '已删除',
    waiting_approval: '待确认',
    skipped: '已跳过',
    created: '已创建'
  }[status] || status || '未知')
}

function effectiveWorkflowStatus(item) {
  const status = item?.status
  if (status !== 'completed') return status
  let summary = item?.result_summary
  if (typeof summary === 'string') {
    try {
      summary = JSON.parse(summary)
    } catch {
      return status
    }
  }
  if (!summary || typeof summary !== 'object') return status
  const successful = summary.successful_nodes ?? summary.completed_nodes
  const failed = Number(summary.failed_nodes || 0)
  const skipped = Number(summary.skipped_nodes || 0)
  if (failed > 0) return 'failed'
  if (successful != null && Number(successful) === 0) {
    return skipped > 0 ? 'skipped' : 'failed'
  }
  return status
}

function workflowNodeTypeLabel(type) {
  return ({
    web_search: '网页搜索',
    code_execution: '代码执行',
    chart_generation: '图表生成',
    file_processing: '文件处理',
    llm_call: '模型调用',
    conditional: '条件分支',
    human_approval: '人工确认',
    http_request: '网络请求',
    data_transform: '数据转换'
  }[type] || type || '节点')
}

function workflowNodeStatusLabel(node) {
  if (node.error) return '失败'
  if (node.degraded) return '完成（降级）'
  if (node.status === 'running') return '执行中'
  if (node.status === 'completed') return '已完成'
  if (node.status === 'failed') return '失败'
  if (node.status === 'skipped') return '已跳过'
  return '等待执行'
}

function workflowNodeStatusClass(node) {
  if (node.error) return 'failed'
  if (node.status === 'completed') return 'completed'
  if (node.status === 'running') return 'running'
  if (node.status === 'failed') return 'failed'
  if (node.status === 'skipped') return 'skipped'
  return 'pending'
}

function formatNodeOutput(node) {
  const output = node.output ?? node.result
  if (output === undefined || output === null || output === '') return ''
  if (typeof output === 'string') return output
  try {
    return JSON.stringify(output, null, 2)
  } catch {
    return String(output)
  }
}

async function handleExecute() {
  if (!canExecute.value || executing.value) return
  executing.value = true
  workflowNodes.value = []
  let terminalEventReceived = false
  taskFeedback.start({
    event: 'workflow_started',
    stage: '正在拆解需求，生成工作流节点',
    progress: 0,
    nextAction: '如耗时过长可取消后简化描述'
  })

  try {
    abortController = new AbortController()
    const response = await api.executeWorkflowStream(prompt.value.trim(), sessionId.value, abortController.signal)
    await consumeJsonStream(response, data => {
      if (['workflow_completed', 'workflow_error'].includes(data.event)) terminalEventReceived = true
      handleWorkflowEvent(data)
    })
    if (!terminalEventReceived) {
      taskFeedback.markDisconnected('工作流连接意外结束，输入和节点状态已保留')
    }
  } catch (e) {
    console.error('工作流执行失败:', e)
    if (e.name === 'AbortError') {
      taskFeedback.update({ event: 'workflow_paused', stage: '工作流已取消', nextAction: '调整输入后重新执行' })
    } else if (e.name === 'TypeError' || e.name === 'NetworkError') {
      taskFeedback.markDisconnected('工作流连接中断，输入和节点状态已保留')
    } else {
      taskFeedback.fail(e, { event: 'workflow_error', nextAction: '检查输入后重新执行' })
    }
    if (e.name !== 'AbortError') ElMessage.error('执行失败：' + e.message)
  } finally {
    abortController = null
    executing.value = false
  }
}

function handleTaskFeedbackAction(action) {
  if (action === 'cancel' && abortController) {
    abortController.abort()
  } else if (action === 'retry') {
    handleExecute()
  } else if (action === 'export') {
    exportWorkflow()
  }
}

function handleWorkflowEvent(data) {
  if (data.event === 'workflow_started') {
    if (data.workflow_id && data.workflow_id !== 'pending') workflowId.value = data.workflow_id
    if (data.session_id) sessionId.value = data.session_id
  } else if (data.event === 'task_graph_generated') {
    workflowId.value = data.workflow_id || workflowId.value
    workflowNodes.value = (data.nodes || []).map(node => ({
      ...node,
      name: node.name || node.type,
      description: node.description || '',
      status: 'pending'
    }))
  } else if (data.event === 'node_started') {
    const node = workflowNodes.value.find(item => item.id === data.node_id)
    if (node) {
      node.status = 'running'
      node.error = null
      node.degraded = false
    }
  } else if (data.event === 'node_completed') {
    const node = workflowNodes.value.find(item => item.id === data.node_id)
    if (node) {
      node.status = data.skipped ? 'skipped' : (data.success ? 'completed' : 'failed')
      node.degraded = Boolean(data.degraded)
      node.output = data.data ?? ''
      node.error = data.error || null
      node.durationSeconds = data.duration_seconds ?? null
      node.reason = data.reason || null
    }
  } else if (data.event === 'node_skipped') {
    const node = workflowNodes.value.find(item => item.id === data.node_id)
    if (node) node.status = 'skipped'
  } else if (data.event === 'workflow_completed') {
    if (data.workflow_id) workflowId.value = data.workflow_id
    if (data.session_id) sessionId.value = data.session_id
  }

  const completionRate = Number(data.summary?.completion_rate)
  const completionProgress = Number.isFinite(completionRate)
    ? Math.round(completionRate * 100)
    : (data.status === 'completed' ? 100 : 0)
  const feedbackEvent = data.event === 'workflow_completed'
    ? {
        ...data,
        status: data.status || 'completed',
        progress: completionProgress,
        nextAction: data.status === 'completed'
          ? '查看节点结果或导出工作流'
          : '查看失败或跳过的节点后重试'
      }
    : data.event === 'workflow_error'
      ? { ...data, error: data.message || data.error, nextAction: '检查输入后重新执行' }
      : data
  taskFeedback.update(feedbackEvent, { nodes: workflowNodes.value })
}

async function exportWorkflow() {
  try {
    if (workflowId.value) {
      const data = await api.exportWorkflow(workflowId.value)
      downloadJson(data.export_data, `workflow_${workflowId.value}.json`)
      return
    }
    downloadJson(workflowNodes.value, 'workflow.json')
  } catch (error) {
    ElMessage.error('导出失败：' + (error?.message || '请稍后重试'))
  }
}

function downloadJson(data, filename) {
  const blob = new Blob(
    [JSON.stringify(data, null, 2)],
    { type: 'application/json' }
  )
  const url = URL.createObjectURL(blob)
  const a = document.createElement('a')
  a.href = url
  a.download = filename
  a.click()
  setTimeout(() => URL.revokeObjectURL(url), 100)
}

async function importWorkflow(event) {
  const file = event.target.files?.[0]
  if (!file) return
  try {
    const raw = JSON.parse(await file.text())
    // 兼容 /workflow/export 的原始结构 { workflow_id, export_data: {...} }。
    const data = raw?.export_data && typeof raw.export_data === 'object'
      ? raw.export_data
      : raw
    const fileNodes = Array.isArray(data?.nodes) ? data.nodes : []
    if (fileNodes.length === 0) {
      ElMessage.error('导入失败：文件里没有节点')
      return
    }
    const imported = await api.importWorkflow(data)
    workflowId.value = imported.workflow_id
    // 以后端实际接受的节点为准，避免前端与后端解析结果不一致时画布空白。
    const importedNodes = Array.isArray(imported.nodes) && imported.nodes.length > 0
      ? imported.nodes
      : fileNodes
    workflowNodes.value = importedNodes.map(node => ({
      ...node,
      name: node.name || node.type,
      description: node.description || '',
      status: node.status || 'pending'
    }))
    ElMessage.success('工作流导入成功')
  } catch (error) { ElMessage.error(`导入失败：${error.message}`) }
  event.target.value = ''
}

async function loadHistory(workflowIdValue) {
  try {
    const item = await api.getWorkflowHistoryDetail(workflowIdValue)
    workflowId.value = workflowIdValue
    workflowNodes.value = item.task_graph?.nodes || []
    const status = effectiveWorkflowStatus(item)
    let summary = item.result_summary
    if (typeof summary === 'string') {
      try { summary = JSON.parse(summary) } catch { summary = null }
    }
    const failedNodes = Number(summary?.failed_nodes || 0)
    const skippedNodes = Number(summary?.skipped_nodes || 0)
    const historyError = failedNodes > 0
      ? `本次执行有 ${failedNodes} 个节点失败`
      : skippedNodes > 0
        ? `本次执行有 ${skippedNodes} 个节点被跳过`
        : null
    taskFeedback.reset({
      status: status === 'completed' ? 'completed' : 'failed',
      stage: status === 'skipped' ? '历史工作流未执行成功节点' : '已恢复历史工作流',
      progress: 100,
      error: status === 'completed' ? null : historyError,
      nextAction: status === 'completed' ? '查看节点结果或导出工作流' : '检查节点结果后重新执行'
    })
  } catch (error) {
    taskFeedback.fail(error, {
      event: 'workflow_error',
      stage: '恢复历史工作流失败',
      nextAction: '重试或选择其它历史工作流'
    })
    ElMessage.error('加载历史工作流失败：' + (error?.message || '请稍后重试'))
  }
}

onMounted(async () => {
  try { history.value = (await api.listWorkflowHistory()).items || [] } catch { history.value = [] }
})
</script>

<style scoped>
.workflow-page {
  flex: 1;
  min-height: 0;
  overflow-x: hidden;
  overflow-y: auto;
  -webkit-overflow-scrolling: touch;
  overscroll-behavior: contain;
  background: var(--bg-primary);
  display: flex;
  flex-direction: column;
  color: var(--text-primary);
}

.page-header {
  display: flex;
  align-items: center;
  gap: 16px;
  padding: 16px 24px;
  background: var(--bg-secondary);
  border-bottom: 1px solid var(--border-color);
  flex-wrap: nowrap;
}

.back-btn {
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 6px 12px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-tertiary);
  color: var(--text-primary);
  cursor: pointer;
  flex-shrink: 0;
  white-space: nowrap;
}

.back-btn svg {
  width: 16px;
  height: 16px;
  flex-shrink: 0;
}

.header-title {
  display: flex;
  align-items: center;
  gap: 8px;
  font-size: 18px;
  font-weight: 600;
  white-space: nowrap;
}
.header-title h1 { margin: 0; font: inherit; }

.header-title svg {
  width: 20px;
  height: 20px;
}

.header-actions {
  margin-left: auto;
  display: flex;
  align-items: center;
  gap: 8px;
  flex-shrink: 0;
  flex-direction: row;
  flex-wrap: nowrap;
}

.header-actions input {
  display: none;
}

.export-btn {
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 6px 12px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-tertiary);
  color: var(--text-primary);
  cursor: pointer;
  white-space: nowrap;
  flex-shrink: 0;
}

.export-btn:disabled {
  opacity: 0.5;
  cursor: not-allowed;
}

.page-content {
  display: grid;
  grid-template-columns: 380px 1fr;
  gap: 24px;
  padding: 24px;
  flex: 1;
  min-height: 0;
}

.config-panel {
  background: var(--bg-secondary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-card);
  padding: 24px;
  display: flex;
  flex-direction: column;
  gap: 16px;
  min-width: 0;
}

.form-group {
  display: flex;
  flex-direction: column;
  gap: 6px;
}

.form-group label {
  font-size: 13px;
  font-weight: 500;
  color: var(--text-secondary);
}

.form-group textarea {
  padding: 10px 12px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-tertiary);
  color: var(--text-primary);
  font-size: 14px;
  font-family: inherit;
  resize: vertical;
}

.execute-btn {
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 8px;
  padding: 12px;
  border: none;
  border-radius: var(--radius-control);
  background: var(--accent-color);
  color: white;
  font-size: 14px;
  font-weight: 500;
  cursor: pointer;
}

.execute-btn:disabled {
  opacity: 0.6;
  cursor: not-allowed;
}

.loading-spinner {
  width: 16px;
  height: 16px;
  border: 2px solid rgba(255, 255, 255, 0.3);
  border-top-color: white;
  border-radius: 50%;
  animation: spin 300ms linear infinite;
}

@keyframes spin {
  to { transform: rotate(360deg); }
}

.node-list {
  margin-top: 8px;
  padding-top: 16px;
  border-top: 1px solid var(--border-color);
}

.node-list h4 {
  margin: 0 0 12px;
  font-size: 14px;
}

.node-item {
  padding: 10px;
  background: var(--bg-tertiary);
  border-radius: var(--radius-control);
  margin-bottom: 8px;
}

.node-header {
  display: flex;
  gap: 8px;
  align-items: center;
  margin-bottom: 4px;
}

.node-type {
  font-size: 12px;
  padding: 2px 6px;
  background: var(--accent-color);
  color: white;
  border-radius: var(--radius-control);
}

.node-name {
  font-size: 13px;
  font-weight: 500;
  word-break: keep-all;
  overflow-wrap: break-word;
}

.node-desc {
  font-size: 12px;
  color: var(--text-secondary);
  margin: 0;
  overflow-wrap: break-word;
}

.node-error {
  color: var(--error, #dc2626);
  font-size: 12px;
  margin: 8px 0 0;
  line-height: 1.5;
  white-space: pre-wrap;
  overflow-wrap: break-word;
}

.node-status,
.canvas-node-status {
  font-size: 12px;
  padding: 2px 8px;
  border-radius: var(--radius-card);
  margin-left: auto;
  white-space: nowrap;
}

.node-status.pending,
.canvas-node-status.pending {
  background: var(--bg-secondary);
  color: var(--text-secondary);
}

.node-status.running,
.canvas-node-status.running {
  background: var(--accent-color);
  color: white;
}

.node-status.completed,
.canvas-node-status.completed {
  background: var(--success-bg, rgba(34, 197, 94, 0.15));
  color: var(--success, #16a34a);
}

.node-status.failed,
.canvas-node-status.failed {
  background: var(--error-bg, rgba(239, 68, 68, 0.15));
  color: var(--error, #dc2626);
}

.node-status.skipped,
.canvas-node-status.skipped {
  background: var(--bg-secondary);
  color: var(--text-tertiary);
}

.canvas-node-status {
  display: inline-block;
  margin: 0 0 12px;
}

.preview-panel {
  background: var(--bg-secondary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-card);
  padding: 24px;
  overflow-y: auto;
  min-width: 0;
}

.preview-placeholder {
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  height: 100%;
  gap: 12px;
  color: var(--text-secondary);
}

.preview-placeholder svg {
  width: 64px;
  height: 64px;
  opacity: 0.4;
}

.preview-placeholder .placeholder-running {
  color: var(--text-primary);
  font-weight: 500;
}

.preview-placeholder .placeholder-hint {
  font-size: 12px;
  color: var(--text-secondary);
}

.workflow-canvas {
  display: flex;
  flex-direction: column;
  gap: 16px;
}

.canvas-node {
  background: var(--bg-tertiary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  padding: 16px;
}

.node-badge {
  display: inline-block;
  font-size: 12px;
  padding: 2px 8px;
  background: var(--accent-color);
  color: white;
  border-radius: var(--radius-control);
  margin-bottom: 8px;
}

.canvas-node h3 {
  font-size: 15px;
  margin: 0 0 8px;
  word-break: keep-all;
  overflow-wrap: break-word;
}

.canvas-node p {
  font-size: 13px;
  color: var(--text-secondary);
  margin: 0 0 12px;
  line-height: 1.5;
  overflow-wrap: break-word;
}

.node-output {
  background: var(--bg-primary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  padding: 12px;
}

.node-output pre {
  margin: 0;
  font-size: 12px;
  font-family: monospace;
  white-space: pre-wrap;
  word-break: break-all;
}

@media (max-width: 768px) {
  .page-header { padding: 14px 16px; flex-wrap: wrap; gap: 12px; }
  .header-title { font-size: 16px; }
  .header-actions { width: 100%; margin-left: 0; display: flex; flex-direction: row; flex-wrap: nowrap; gap: 8px; }
  .export-btn { flex: 1; justify-content: center; }
  .page-content {
    grid-template-columns: 1fr;
    padding: 16px;
    gap: 16px;
  }
  .config-panel, .preview-panel { padding: 16px; }
  .preview-panel { min-height: 420px; }
  .preview-placeholder { min-height: 320px; height: auto; text-align: center; line-height: 1.6; }
}
button:focus-visible, textarea:focus-visible, input:focus-visible, select:focus-visible { outline: 2px solid var(--focus-ring-color); outline-offset: 2px; }
</style>
