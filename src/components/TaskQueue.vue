<template>
  <div v-if="visible" class="task-queue-overlay" @click="close">
    <div
      ref="dialogRef"
      class="task-queue-window"
      role="dialog"
      aria-modal="true"
      aria-labelledby="task-queue-title"
      tabindex="-1"
      @click.stop
    >
      <!-- 窗口头部 -->
      <div class="task-queue-header">
        <h3 id="task-queue-title" class="task-queue-title">任务队列</h3>
        <button class="icon-btn" type="button" title="关闭" aria-label="关闭任务队列" @click="close">
          <svg
            width="18"
            height="18"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
          >
            <line x1="18" y1="6" x2="6" y2="18"></line>
            <line x1="6" y1="6" x2="18" y2="18"></line>
          </svg>
        </button>
      </div>

      <!-- 状态概览 -->
      <div class="status-overview">
        <p class="status-scope">统计范围：{{ statsScopeHint }}（与下方列表同源）</p>
        <div class="status-card">
          <div class="status-value">{{ stats.pending }}</div>
          <div class="status-label">等待中</div>
        </div>
        <div class="status-card running">
          <div class="status-value">{{ stats.running }}</div>
          <div class="status-label">运行中</div>
        </div>
        <div class="status-card completed">
          <div class="status-value">{{ stats.completed }}</div>
          <div class="status-label">已完成</div>
        </div>
        <div class="status-card failed">
          <div class="status-value">{{ stats.failed }}</div>
          <div class="status-label">失败</div>
        </div>
        <div class="status-card timeout">
          <div class="status-value">{{ stats.timeout }}</div>
          <div class="status-label">等待超时</div>
        </div>
        <div class="status-card cancelled">
          <div class="status-value">{{ stats.cancelled }}</div>
          <div class="status-label">已取消</div>
        </div>
      </div>

      <!-- 筛选与搜索 -->
      <div class="task-filters" role="search" aria-label="任务筛选">
        <select
          v-model="taskTypeFilter"
          class="task-filter-select"
          aria-label="按任务类型筛选"
        >
          <option value="">全部类型</option>
          <option v-for="type in taskTypeOptions" :key="type.value" :value="type.value">
            {{ type.label }}
          </option>
        </select>
        <select
          v-model="taskStatusFilter"
          class="task-filter-select"
          aria-label="按任务状态筛选"
        >
          <option value="">全部状态</option>
          <option v-for="status in taskStatusOptions" :key="status.value" :value="status.value">
            {{ status.label }}
          </option>
        </select>
        <input
          v-model="taskSearch"
          class="task-search-input"
          type="search"
          placeholder="搜索任务 ID 或标题"
          aria-label="搜索任务 ID 或标题"
        />
        <button
          v-if="hasActiveFilters"
          type="button"
          class="filter-reset-btn"
          @click="resetFilters"
        >
          清除筛选
        </button>
        <p class="filter-summary">{{ filterSummary }}</p>
      </div>

      <!-- 任务列表 -->
      <div class="task-list-section">
        <div v-if="loading" class="loading-state">
          <div class="loading-spinner"></div>
          <p>加载中...</p>
        </div>

        <div v-else-if="loadError" class="empty-state" role="alert">
          <p>任务列表加载失败：{{ loadError }}</p>
          <button type="button" class="retry-btn" @click="loadTasks">重试</button>
        </div>

        <div v-else-if="filteredTasks.length === 0" class="empty-state">
          <svg
            width="64"
            height="64"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.5"
          >
            <polyline points="22 12 18 12 15 21 9 3 6 12 2 12"></polyline>
          </svg>
          <p>{{ tasks.length === 0 ? '暂无任务' : '没有匹配的任务' }}</p>
          <button
            v-if="tasks.length > 0 && hasActiveFilters"
            type="button"
            class="retry-btn"
            @click="resetFilters"
          >
            清除筛选
          </button>
        </div>

        <div v-else class="task-list">
          <div
            v-for="task in pagedTasks"
            :key="task.task_id"
            class="task-item"
            :class="displayStatus(task)"
          >
            <div class="task-header">
              <div class="task-info">
                <span class="task-title">{{ getTaskTitle(task) }}</span>
              </div>
              <span class="task-status" :class="displayStatus(task)">
                {{ getStatusLabel(displayStatus(task)) }}
              </span>
            </div>

            <div class="task-subline">
              <span class="task-type-badge" :class="getTaskTypeClass(task.task_type)">
                {{ getTaskTypeLabel(task.task_type) }}
              </span>
              <span class="task-id" :title="task.task_id">{{ task.task_id.slice(0, 8) }}...</span>
            </div>

            <div class="task-progress-section">
              <div class="progress-bar">
                <div
                  class="progress-fill"
                  :class="displayStatus(task)"
                  :style="{ width: task.progress + '%' }"
                ></div>
              </div>
              <div class="progress-text">{{ task.progress }}%</div>
            </div>

            <div class="task-message" :class="{ stale: isStalePending(task) }">
              {{ getTaskMessage(task) }}
            </div>

            <div class="task-meta">
              <span class="task-time">
                <svg
                  width="14"
                  height="14"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="2"
                >
                  <circle cx="12" cy="12" r="10"></circle>
                  <polyline points="12 6 12 12 16 14"></polyline>
                </svg>
                {{ formatTime(task.created_at) }}
              </span>
              <div class="task-actions">
                <button
                  v-if="displayStatus(task) === 'running' || (task.status === 'pending' && !isStalePending(task))"
                  class="action-btn cancel"
                  @click="cancelTask(task.task_id)"
                >
                  取消
                </button>
                <button
                  v-if="displayStatus(task) === 'failed' || displayStatus(task) === 'timeout'"
                  class="action-btn retry"
                  @click="retryTask(task.task_id)"
                >
                  重试
                </button>
              </div>
            </div>
          </div>
        </div>
      </div>

      <div
        v-if="!loading && !loadError && totalPages > 1"
        class="pagination-bar"
        aria-label="任务列表分页"
      >
        <button
          type="button"
          class="pagination-btn"
          :disabled="currentPage === 1"
          @click="currentPage -= 1"
        >
          上一页
        </button>
        <span class="pagination-info">第 {{ currentPage }} / {{ totalPages }} 页</span>
        <button
          type="button"
          class="pagination-btn"
          :disabled="currentPage === totalPages"
          @click="currentPage += 1"
        >
          下一页
        </button>
      </div>

      <!-- 自动刷新开关 -->
      <div class="auto-refresh-section">
        <label class="switch-label">
          <input v-model="autoRefresh" type="checkbox" class="switch-input" />
          <span class="switch-text">自动刷新</span>
          <span class="refresh-interval">({{ refreshInterval }}秒)</span>
        </label>
      </div>
    </div>
  </div>
</template>

<script setup>
  import { ref, computed, onMounted, onUnmounted, watch } from 'vue'
  import { api } from '@/utils/api/index'
  import { ElMessage, ElMessageBox } from 'element-plus'
  import { useDialogA11y } from '@/composables/useDialogA11y'

  // 等待超过 10 分钟仍未执行的任务视为丢失（与后端 STALE_PENDING_SECONDS 对齐）
  const STALE_PENDING_MS = 10 * 60 * 1000

  const props = defineProps({
    visible: { type: Boolean, default: false }
  })

  const emit = defineEmits(['close'])
  const dialogRef = ref(null)

  // 状态管理
  const loading = ref(false)
  const tasks = ref([])
  const totalTasks = ref(0)
  const loadError = ref('')
  const autoRefresh = ref(true)
  const refreshInterval = ref(10)
  const taskTypeFilter = ref('')
  const taskStatusFilter = ref('')
  const taskSearch = ref('')
  const currentPage = ref(1)
  const pageSize = 10
  let refreshTimer = null

  // 后端任务词表用 success，历史/兼容值可能为 completed，统一归一化后再统计
  const normalizeStatus = status => {
    const value = String(status || '').toLowerCase()
    return value === 'completed' ? 'success' : value
  }

  // 等待超时的 pending 任务：后端会在下次列表请求时标记为 timeout，前端先给即时反馈
  const isStalePending = task => {
    if (normalizeStatus(task.status) !== 'pending' || !task.created_at) return false
    const createdAt = new Date(task.created_at).getTime()
    if (Number.isNaN(createdAt)) return false
    return Date.now() - createdAt > STALE_PENDING_MS
  }

  const displayStatus = task => {
    if (isStalePending(task)) return 'timeout'
    return normalizeStatus(task.status)
  }

  // 统计信息
  const stats = computed(() => {
    const counts = { pending: 0, running: 0, completed: 0, failed: 0, timeout: 0, cancelled: 0 }
    for (const task of tasks.value) {
      const status = displayStatus(task)
      if (status === 'success') counts.completed += 1
      else if (status === 'pending' || status === 'retrying') counts.pending += 1
      else if (status === 'running') counts.running += 1
      else if (status === 'failed') counts.failed += 1
      else if (status === 'timeout') counts.timeout += 1
      else if (status === 'cancelled') counts.cancelled += 1
    }
    return counts
  })

  // 统计卡片口径与列表一致；总数超过加载上限时明确说明只统计已展示部分
  const statsScopeHint = computed(() => {
    const shown = tasks.value.length
    if (totalTasks.value > shown) {
      return `共 ${totalTasks.value} 条，统计最近 ${shown} 条`
    }
    return `共 ${shown} 条`
  })

  const TASK_TYPE_LABELS = {
    project_generate: '项目生成',
    code_generate: '代码生成',
    modify_with_test: '修改并测试',
    ppt_generate: 'PPT 生成',
    ppt_generation: 'PPT 生成',
    file_process: '文件处理'
  }

  const TASK_TYPE_CLASSES = {
    project_generate: 'type-project',
    code_generate: 'type-code',
    modify_with_test: 'type-code',
    ppt_generate: 'type-ppt',
    ppt_generation: 'type-ppt',
    file_process: 'type-file'
  }

  const getTaskTypeLabel = type => TASK_TYPE_LABELS[type] || '异步任务'

  const taskTypeOptions = computed(() => {
    const seen = new Map()
    for (const task of tasks.value) {
      if (!seen.has(task.task_type)) {
        seen.set(task.task_type, getTaskTypeLabel(task.task_type))
      }
    }
    return Array.from(seen, ([value, label]) => ({ value, label })).sort((a, b) =>
      a.label.localeCompare(b.label, 'zh-CN')
    )
  })

  const taskStatusOptions = [
    { value: 'pending', label: '等待中' },
    { value: 'running', label: '运行中' },
    { value: 'success', label: '已完成' },
    { value: 'failed', label: '失败' },
    { value: 'timeout', label: '等待超时' },
    { value: 'cancelled', label: '已取消' }
  ]

  const filteredTasks = computed(() => {
    const keyword = taskSearch.value.trim().toLowerCase()
    return tasks.value.filter(task => {
      if (taskTypeFilter.value && task.task_type !== taskTypeFilter.value) return false
      if (taskStatusFilter.value && displayStatus(task) !== taskStatusFilter.value) return false
      if (keyword) {
        const haystack = `${task.task_id || ''} ${task.title || ''}`.toLowerCase()
        if (!haystack.includes(keyword)) return false
      }
      return true
    })
  })

  const totalPages = computed(() =>
    Math.max(1, Math.ceil(filteredTasks.value.length / pageSize))
  )

  const pagedTasks = computed(() => {
    const start = (currentPage.value - 1) * pageSize
    return filteredTasks.value.slice(start, start + pageSize)
  })

  const hasActiveFilters = computed(
    () => Boolean(taskTypeFilter.value || taskStatusFilter.value || taskSearch.value.trim())
  )

  const filterSummary = computed(() => {
    const loaded = tasks.value.length
    const total = Number(totalTasks.value) || loaded
    const suffix = total > loaded ? `，服务端共 ${total} 条` : ''
    return `显示 ${filteredTasks.value.length} / ${loaded} 条${suffix}`
  })

  const resetFilters = () => {
    taskTypeFilter.value = ''
    taskStatusFilter.value = ''
    taskSearch.value = ''
    currentPage.value = 1
  }

  watch([taskTypeFilter, taskStatusFilter, taskSearch], () => {
    currentPage.value = 1
  })

  watch(totalPages, value => {
    if (currentPage.value > value) currentPage.value = value
  })

  const getTaskTitle = task => {
    const typeLabel = getTaskTypeLabel(task.task_type)
    // 后端按业务参数派生 title，前端兜底到类型名，避免 uuid 作为主标题
    const subject = String(task.title || '').trim()
    if (!subject) return typeLabel
    const short = subject.length > 30 ? `${subject.slice(0, 30)}...` : subject
    return `${typeLabel} · ${short}`
  }

  const getTaskMessage = task => {
    if (isStalePending(task)) return '等待超时：超过 10 分钟仍未执行，可重试'
    const message = String(task.progress_message || '').trim()
    if (message) return message
    const status = displayStatus(task)
    if (status === 'failed') return String(task.error_message || '').trim() || '任务执行失败'
    if (status === 'timeout') {
      return String(task.error_message || '').trim() || '任务等待超时，请重试'
    }
    if (status === 'success') return '任务已完成'
    if (status === 'cancelled') return '任务已取消'
    if (status === 'running') return '任务执行中...'
    return '等待执行...'
  }

  // 加载任务列表
  const loadTasks = async () => {
    loading.value = true
    loadError.value = ''
    try {
      const response = await api.request('/tasks?status=&page=1&page_size=50', { method: 'GET' })
      const data = response.ok ? await response.json() : { tasks: [] }
      if (!response.ok) {
        loadError.value = `服务返回 ${response.status}，请稍后重试`
        return
      }
      if (data && data.tasks) {
        tasks.value = data.tasks
        totalTasks.value = Number(data.total) || data.tasks.length
      }
    } catch (error) {
      console.error('加载任务列表失败:', error)
      loadError.value = error?.message || '网络异常'
    } finally {
      loading.value = false
    }
  }

  // 取消任务
  const cancelTask = async taskId => {
    try {
      await ElMessageBox.confirm('确定要取消此任务吗？', '确认', { confirmButtonText: '确定', cancelButtonText: '取消', type: 'warning' })
    } catch {
      return
    }

    try {
      const success = await api.cancelTask(taskId)
      if (success) {
        await loadTasks()
      }
    } catch (error) {
      console.error('取消任务失败:', error)
      ElMessage.error(`取消任务失败：${error?.message || '未知错误'}`)
    }
  }

  // 重试任务
  const retryTask = async taskId => {
    try {
      const result = await api.retryTask(taskId)
      if (result?.success !== false) {
        await loadTasks()
      } else {
        throw new Error('服务器拒绝重试任务')
      }
    } catch (error) {
      console.error('重试任务失败:', error)
    }
  }

  const getTaskTypeClass = type => TASK_TYPE_CLASSES[type] || 'type-default'

  // 状态标签；success 为后端词表，completed 为兼容旧值
  const getStatusLabel = status => {
    const statusMap = {
      pending: '等待中',
      running: '运行中',
      success: '已完成',
      completed: '已完成',
      failed: '失败',
      timeout: '等待超时',
      retrying: '重试中',
      cancelled: '已取消'
    }
    return statusMap[status] || status
  }

  // 格式化时间
  const formatTime = timeString => {
    if (!timeString) return ''
    const date = new Date(timeString)
    const now = new Date()
    const diff = now - date
    const minutes = Math.floor(diff / 60000)
    const hours = Math.floor(minutes / 60)
    const days = Math.floor(hours / 24)

    if (minutes < 1) return '刚刚'
    if (minutes < 60) return `${minutes}分钟前`
    if (hours < 24) return `${hours}小时前`
    if (days < 7) return `${days}天前`
    return date.toLocaleDateString('zh-CN')
  }

  // 自动刷新控制
  const startAutoRefresh = () => {
    if (refreshTimer) {
      clearInterval(refreshTimer)
    }

    if (autoRefresh.value) {
      refreshTimer = setInterval(() => {
        loadTasks()
      }, refreshInterval.value * 1000)
    }
  }

  // 关闭
  const close = () => {
    emit('close')
  }

  useDialogA11y(dialogRef, () => props.visible, close)

  // 生命周期
  onMounted(() => {
    if (props.visible) {
      loadTasks()
      startAutoRefresh()
    }
  })

  onUnmounted(() => {
    if (refreshTimer) {
      clearInterval(refreshTimer)
    }
  })

  // 监听 visible 变化
  watch(
    () => props.visible,
    newVal => {
      if (newVal) {
        loadTasks()
        startAutoRefresh()
      } else {
        if (refreshTimer) {
          clearInterval(refreshTimer)
        }
      }
    }
  )
</script>

<style scoped>
  .task-queue-overlay {
    position: fixed;
    top: 0;
    left: 0;
    right: 0;
    bottom: 0;
    background: rgba(0, 0, 0, 0.5);
    display: flex;
    align-items: center;
    justify-content: center;
    z-index: 10000;
    backdrop-filter: blur(4px);
  }

  .task-queue-window {
    width: 90%;
    max-width: 700px;
    max-height: min(600px, 85vh);
    height: auto;
    background: var(--bg-primary);
    border-radius: var(--radius-card);
    box-shadow: var(--shadow-md);
    display: flex;
    flex-direction: column;
    overflow: hidden;
  }

  .task-queue-header {
    display: flex;
    justify-content: space-between;
    align-items: center;
    padding: 16px 20px;
    background: linear-gradient(135deg, var(--primary) 0%, var(--color-primary-400) 100%);
    color: white;
  }

  .task-queue-title {
    margin: 0;
    font-size: 18px;
    font-weight: 600;
  }

  .icon-btn {
    padding: 6px;
    background: rgba(255, 255, 255, 0.2);
    border: none;
    border-radius: var(--radius-control);
    cursor: pointer;
    transition: all 150ms;
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .icon-btn:hover {
    background: rgba(255, 255, 255, 0.3);
  }

  .status-overview {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(96px, 1fr));
    gap: 12px;
    padding: 16px 20px;
    background: var(--bg-secondary);
    border-bottom: 1px solid var(--border-color);
  }

  .status-scope {
    grid-column: 1 / -1;
    margin: 0;
    font-size: 12px;
    color: var(--text-tertiary);
  }

  .status-card {
    padding: 12px;
    background: var(--bg-primary);
    border-radius: var(--radius-control);
    text-align: center;
    box-shadow: var(--shadow-sm);
  }

  .status-card.running {
    border-left: 3px solid var(--primary);
  }

  .status-card.completed {
    border-left: 3px solid var(--success);
  }

  .status-card.failed {
    border-left: 3px solid var(--danger);
  }

  .status-card.timeout {
    border-left: 3px solid var(--warning);
  }

  .status-card.cancelled {
    border-left: 3px solid var(--text-tertiary);
  }

  .status-value {
    font-size: 24px;
    font-weight: 600;
    color: var(--text-primary);
    margin-bottom: 4px;
  }

  .status-label {
    font-size: 12px;
    color: var(--text-tertiary);
  }

  .task-filters {
    display: grid;
    grid-template-columns: 1fr 1fr 1.4fr auto;
    gap: 8px;
    padding: 12px 20px;
    background: var(--bg-primary);
    border-bottom: 1px solid var(--border-color);
    flex-shrink: 0;
  }

  .task-filter-select,
  .task-search-input {
    min-width: 0;
    padding: 8px 10px;
    border: 1px solid var(--control-border);
    border-radius: var(--radius-control);
    background: var(--surface-raised);
    color: var(--text-primary);
    font-size: 13px;
    outline: none;
  }

  .task-filter-select:focus,
  .task-search-input:focus {
    border-color: var(--primary);
    box-shadow: none;
  }

  .filter-reset-btn {
    padding: 8px 12px;
    border: 1px solid var(--control-border);
    border-radius: var(--radius-control);
    background: var(--surface-raised);
    color: var(--text-secondary);
    font-size: 13px;
    cursor: pointer;
  }

  .filter-reset-btn:hover {
    border-color: var(--primary);
    color: var(--primary);
  }

  .filter-summary {
    grid-column: 1 / -1;
    margin: 0;
    font-size: 12px;
    color: var(--text-tertiary);
  }

  .task-list-section {
    flex: 1;
    overflow-y: auto;
    padding: 0 20px;
  }

  .loading-state,
  .empty-state {
    display: flex;
    flex-direction: column;
    align-items: center;
    justify-content: center;
    height: 200px;
    gap: 12px;
    color: var(--text-tertiary);
  }

  .loading-spinner {
    width: 40px;
    height: 40px;
    border: 3px solid var(--bg-tertiary);
    border-top: 3px solid var(--primary);
    border-radius: 50%;
    animation: spin 1s linear infinite;
  }

  .retry-btn {
    padding: 6px 14px;
    border: 1px solid var(--control-border);
    border-radius: var(--radius-control);
    background: var(--surface-raised);
    color: var(--text-primary);
    cursor: pointer;
  }

  .retry-btn:hover {
    border-color: var(--primary);
    color: var(--primary);
  }

  @keyframes spin {
    0% {
      transform: rotate(0deg);
    }
    100% {
      transform: rotate(360deg);
    }
  }

  .task-list {
    display: flex;
    flex-direction: column;
    gap: 12px;
    padding: 16px 0;
  }

  .task-item {
    padding: 16px;
    background: var(--bg-primary);
    border: 1px solid var(--border-color);
    border-radius: var(--radius-control);
    transition: all 150ms;
  }

  .task-item:hover {
    border-color: var(--primary);
    box-shadow: var(--shadow-md);
  }

  .task-item.pending {
    border-left: 3px solid var(--warning);
  }

  .task-item.running {
    border-left: 3px solid var(--primary);
  }

  .task-item.completed {
    border-left: 3px solid var(--success);
    opacity: 0.8;
  }

  .task-item.failed {
    border-left: 3px solid var(--danger);
  }

  .task-item.timeout {
    border-left: 3px solid var(--warning);
  }

  .task-header {
    display: flex;
    justify-content: space-between;
    align-items: center;
    margin-bottom: 12px;
  }

  .task-info {
    display: flex;
    align-items: center;
    gap: 8px;
  }

  .task-title {
    font-size: 15px;
    font-weight: 600;
    color: var(--text-primary);
    line-height: 1.4;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .task-subline {
    display: flex;
    align-items: center;
    gap: 8px;
    margin-bottom: 12px;
  }

  .task-type-badge {
    padding: 4px 8px;
    background: var(--bg-tertiary);
    border-radius: var(--radius-control);
    font-size: 12px;
    font-weight: 500;
    color: var(--text-secondary);
  }

  .task-type-badge.type-project {
    background: var(--primary-50);
    color: var(--primary);
  }
  .task-type-badge.type-code {
    background: var(--success-bg);
    color: var(--success);
  }
  .task-type-badge.type-ppt {
    background: var(--warning-bg);
    color: var(--warning);
  }
  .task-type-badge.type-file {
    background: #f9f0ff;
    color: var(--color-primary-700);
  }

  .task-id {
    font-size: 12px;
    color: var(--text-tertiary);
    font-family: monospace;
  }

  .task-status {
    padding: 4px 8px;
    border-radius: var(--radius-control);
    font-size: 12px;
    font-weight: 500;
  }

  .task-status.pending {
    background: var(--warning-bg);
    color: var(--warning);
  }
  .task-status.running {
    background: var(--primary-50);
    color: var(--primary);
  }
  .task-status.completed {
    background: var(--success-bg);
    color: var(--success);
  }
  .task-status.failed {
    background: var(--danger-bg);
    color: var(--danger);
  }
  .task-status.timeout {
    background: var(--warning-bg);
    color: var(--warning);
  }

  .task-progress-section {
    display: flex;
    align-items: center;
    gap: 12px;
    margin-bottom: 8px;
  }

  .progress-bar {
    flex: 1;
    height: 8px;
    background: var(--bg-tertiary);
    border-radius: var(--radius-control);
    overflow: hidden;
  }

  .progress-fill {
    height: 100%;
    background: var(--primary);
    transition: width 200ms;
  }

  .progress-fill.running {
    animation: progress-pulse 2s infinite;
  }

  @keyframes progress-pulse {
    0%,
    100% {
      opacity: 1;
    }
    50% {
      opacity: 0.7;
    }
  }

  .progress-text {
    font-size: 14px;
    font-weight: 600;
    color: var(--text-secondary);
    min-width: 45px;
    text-align: right;
  }

  .task-message {
    font-size: 13px;
    color: var(--text-secondary);
    margin-bottom: 12px;
    padding: 8px;
    background: var(--bg-secondary);
    border-radius: var(--radius-control);
  }

  .task-message.stale {
    color: var(--danger);
    background: var(--danger-bg);
  }

  .task-meta {
    display: flex;
    justify-content: space-between;
    align-items: center;
  }

  .task-time {
    display: flex;
    align-items: center;
    gap: 6px;
    font-size: 12px;
    color: var(--text-tertiary);
  }

  .task-actions {
    display: flex;
    gap: 8px;
  }

  .action-btn {
    padding: 4px 12px;
    border: none;
    border-radius: var(--radius-control);
    font-size: 12px;
    cursor: pointer;
    transition: all 150ms;
  }

  .action-btn.cancel {
    background: #ff4d4f;
    color: white;
  }

  .action-btn.cancel:hover {
    background: #ff7875;
  }

  .action-btn.retry {
    background: var(--primary);
    color: white;
  }

  .action-btn.retry:hover {
    background: #40a9ff;
  }

  .auto-refresh-section {
    padding: 12px 20px;
    background: var(--bg-secondary);
    border-top: 1px solid var(--border-color);
  }

  .pagination-bar {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 12px;
    padding: 10px 20px;
    background: var(--bg-primary);
    border-top: 1px solid var(--border-color);
    flex-shrink: 0;
  }

  .pagination-btn {
    padding: 6px 12px;
    border: 1px solid var(--control-border);
    border-radius: var(--radius-control);
    background: var(--surface-raised);
    color: var(--text-primary);
    font-size: 12px;
    cursor: pointer;
  }

  .pagination-btn:disabled {
    opacity: 0.45;
    cursor: not-allowed;
  }

  .pagination-info {
    font-size: 12px;
    color: var(--text-tertiary);
  }

  .switch-label {
    display: flex;
    align-items: center;
    gap: 12px;
    cursor: pointer;
  }

  .switch-input {
    width: 18px;
    height: 18px;
    cursor: pointer;
  }

  .switch-text {
    font-size: 14px;
    color: var(--text-secondary);
  }

  .refresh-interval {
    font-size: 12px;
    color: var(--text-tertiary);
  }

  @media (max-width: 600px) {
    .task-filters {
      grid-template-columns: 1fr 1fr;
    }

    .task-search-input {
      grid-column: 1 / -1;
    }
  }
</style>
