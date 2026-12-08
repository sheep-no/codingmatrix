<template>
  <div class="agent-workspace">
    <!-- Progress bar -->
    <div v-if="stages && stages.length > 0" class="progress-bar-section">
      <div class="progress-meta">
        <span class="progress-label">
          项目执行
          <small v-if="allStagesCompleted">已完成 · 共 {{ stages.length }} 个阶段</small>
          <small v-else>{{ completedStageCount }} / {{ stages.length }} 个阶段完成</small>
        </span>
        <span class="progress-value">{{ allStagesCompleted ? '已完成' : `${displayProgress}%` }}</span>
        <span v-if="eta" class="progress-eta">{{ eta }}</span>
      </div>
      <div class="progress-track" role="progressbar" aria-label="项目执行进度" :aria-valuenow="displayProgress" aria-valuemin="0" aria-valuemax="100">
        <div class="progress-fill" :style="{ width: `${displayProgress}%` }"></div>
      </div>
    </div>

    <!-- Timeline -->
    <div v-if="stages && stages.length > 0" class="timeline">
      <div
        v-for="(stage, index) in stages"
        :key="stage.id"
        class="timeline-item"
        :class="[`status-${stage.status}`, { expanded: expandedStages[stage.id] }]"
      >
        <div class="timeline-connector">
          <div class="timeline-dot">
            <svg v-if="stage.status === 'completed'" viewBox="0 0 16 16" fill="currentColor" class="dot-icon"><path d="M13.78 4.22a.75.75 0 010 1.06l-7.25 7.25a.75.75 0 01-1.06 0L2.22 9.28a.75.75 0 011.06-1.06L6 10.94l6.72-6.72a.75.75 0 011.06 0z"/></svg>
            <svg v-else-if="stage.status === 'failed'" viewBox="0 0 16 16" fill="currentColor" class="dot-icon"><path d="M3.72 3.72a.75.75 0 011.06 0L8 6.94l3.22-3.22a.75.75 0 111.06 1.06L9.06 8l3.22 3.22a.75.75 0 11-1.06 1.06L8 9.06l-3.22 3.22a.75.75 0 01-1.06-1.06L6.94 8 3.72 4.78a.75.75 0 010-1.06z"/></svg>
            <div v-else-if="stage.status === 'running'" class="dot-pulse"></div>
            <div v-else class="dot-empty"></div>
          </div>
          <div v-if="index < stages.length - 1" class="timeline-line"></div>
        </div>

        <div class="timeline-body">
          <button class="stage-header" type="button" :aria-expanded="Boolean(expandedStages[stage.id])" :disabled="!stage.thinking?.length" @click="toggleStage(stage.id)">
            <span class="stage-name">{{ stage.name }}</span>
            <div class="stage-right">
              <span v-if="stage.status === 'running' && stage.progress > 0" class="stage-progress">{{ stage.progress }}%</span>
              <span class="stage-status-tag" :class="`tag-${stage.status}`">{{ statusText(stage.status) }}</span>
              <svg
                v-if="stage.thinking && stage.thinking.length > 0"
                class="expand-icon"
                :class="{ rotated: expandedStages[stage.id] }"
                viewBox="0 0 20 20"
                fill="currentColor"
              >
                <path fill-rule="evenodd" d="M5.293 7.293a1 1 0 011.414 0L10 10.586l3.293-3.293a1 1 0 111.414 1.414l-4 4a1 1 0 01-1.414 0l-4-4a1 1 0 010-1.414z" clip-rule="evenodd"/>
              </svg>
            </div>
          </button>
          <div v-if="stage.status === 'running'" class="stage-progress-bar">
            <div class="stage-progress-fill" :style="{ width: `${stage.progress}%` }"></div>
          </div>
        </div>

        <div v-if="expandedStages[stage.id] && stage.thinking && stage.thinking.length > 0" class="thinking-panel">
          <div v-for="(t, ti) in stage.thinking" :key="ti" class="thinking-entry">
            <div class="thinking-header">
              <span class="thinking-agent">{{ t.agent }}</span>
              <span v-if="t.model" class="thinking-model">{{ t.model }}</span>
              <span class="thinking-time">{{ formatTime(t.timestamp) }}</span>
            </div>
            <div class="thinking-body">{{ t.message }}</div>
          </div>
        </div>
      </div>
    </div>

    <!-- Decisions -->
    <div v-if="decisions && decisions.length > 0" class="decisions-panel">
      <div class="decisions-title">
        <span>需要确认的决策</span>
        <span class="decisions-count">{{ decisions.length }}</span>
      </div>
      <div v-for="decision in decisions" :key="decision.id" class="decision-card">
        <div class="decision-question">{{ decision.question }}</div>
        <div class="decision-context">{{ decision.context }}</div>
        <div class="decision-options">
          <button
            v-for="option in (decision.options || [])"
            :key="option.label"
            class="decision-btn"
            :class="{ active: decisionAnswers[decision.id] === option.label, default: option.label === decision.default }"
            @click="$emit('select-decision', decision.id, option.label)"
          >
            <span class="option-label">{{ option.label }}</span>
            <span class="option-desc">{{ option.description }}</span>
          </button>
        </div>
        <div class="decision-actions">
          <button class="btn-decision btn-decision-secondary" @click="$emit('use-default', decision.id)">默认值</button>
          <button class="btn-decision btn-decision-primary" @click="$emit('submit-decision')">确认</button>
        </div>
      </div>
    </div>

    <div v-if="activityItems.length > 0" ref="activityRef" class="activity-stream">
      <div class="activity-head">
        <span class="activity-title">执行过程</span>
        <span class="activity-count">{{ activityItems.length }}</span>
      </div>
      <div
        v-for="item in activityItems"
        :key="item.key"
        class="activity-card"
        :class="`activity-${item.kind}`"
      >
        <div v-if="item.kind === 'mode'" class="activity-body">
          <div class="activity-meta">
            <span class="activity-kind">管线</span>
            <span class="tool-name">{{ item.data.engine }}</span>
            <span class="thinking-phase-tag">{{ item.data.incremental ? '增量' : '新建' }}</span>
            <span class="thinking-phase-tag">{{ item.data.tools === 'frozen' ? '冻结直写' : '可探盘' }}</span>
            <span class="thinking-item-time">{{ formatTime(item.data.timestamp) }}</span>
          </div>
          <pre class="activity-text">{{ item.data.message }}</pre>
        </div>
        <div v-else-if="item.kind === 'thinking'" class="activity-body">
          <div class="activity-meta">
            <span class="activity-kind">思考</span>
            <span class="thinking-agent-name">{{ item.data.agent }}</span>
            <span v-if="item.data.model" class="thinking-model-badge">{{ item.data.model }}</span>
            <span v-if="item.data.phase" class="thinking-phase-tag">{{ item.data.phase }}</span>
            <span v-if="item.data.streaming" class="thinking-streaming-indicator">
              <span class="thinking-streaming-dot"></span>
              生成中
            </span>
            <span class="thinking-item-time">{{ formatTime(item.data.timestamp) }}</span>
          </div>
          <pre class="activity-text">{{ item.data.message }}</pre>
        </div>
        <div v-else-if="item.kind === 'tool'" class="activity-body">
          <div class="activity-meta">
            <span class="activity-kind">工具</span>
            <span class="tool-name">{{ item.data.tool }}</span>
            <span class="tool-status" :class="`status-${item.data.status}`">{{ item.data.status === 'running' ? '执行中' : '完成' }}</span>
            <span v-if="item.data.round" class="thinking-phase-tag">第 {{ item.data.round }} 轮</span>
            <span class="thinking-item-time">{{ formatTime(item.data.timestamp) }}</span>
          </div>
          <div v-if="paramText(item.data.params)" class="tool-params">{{ paramText(item.data.params) }}</div>
          <div v-if="item.data.result" class="tool-result">{{ item.data.result }}</div>
        </div>
        <button
          v-else-if="item.kind === 'file'"
          type="button"
          class="activity-body file-card"
          @click="$emit('select-file', item.data)"
        >
          <div class="activity-meta">
            <span class="activity-kind">文件</span>
            <span class="file-path">{{ item.data.operation === 'update' ? '更新' : '写入' }} {{ item.data.path }}</span>
            <span class="file-stat">{{ item.data.lineCount || 0 }} 行</span>
            <span v-if="item.data.fileSizeHuman" class="file-stat">{{ item.data.fileSizeHuman }}</span>
            <span class="thinking-item-time">{{ formatTime(item.data.timestamp) }}</span>
          </div>
          <pre v-if="filePreview(item.data.content)" class="activity-text file-preview">{{ filePreview(item.data.content) }}</pre>
        </button>
      </div>
    </div>

    <!-- Merged sections -->
    <div v-if="(executionSteps && executionSteps.length > 0) || (logs && logs.length > 0)" class="merged-sections">
      <!-- Thinking -->
      <div v-if="false" class="merged-section">
        <div class="merged-section-header" @click="toggleMerged('thinking')">
          <div class="merged-header-left">
            <span class="merged-dot thinking-dot-bg"></span>
            <span class="merged-title">Agent 思考过程</span>
            <span class="merged-count">{{ thinkingMessages.length }}</span>
          </div>
          <div class="merged-header-right">
            <button class="merged-clear-btn" @click.stop="$emit('clear-thinking')">清空</button>
            <svg class="merged-expand-icon" :class="{ rotated: mergedExpanded.thinking }" viewBox="0 0 20 20" fill="currentColor">
              <path fill-rule="evenodd" d="M5.293 7.293a1 1 0 011.414 0L10 10.586l3.293-3.293a1 1 0 111.414 1.414l-4 4a1 1 0 01-1.414 0l-4-4a1 1 0 010-1.414z" clip-rule="evenodd"/>
            </svg>
          </div>
        </div>
        <div v-if="mergedExpanded.thinking" class="merged-section-body">
          <div class="thinking-timeline-merged">
            <div v-for="(msg, index) in thinkingMessages" :key="index" class="thinking-item-merged">
              <div class="thinking-item-dot"></div>
              <div class="thinking-item-content">
                <div class="thinking-item-meta">
                  <span class="thinking-agent-name">{{ msg.agent }}</span>
                  <span v-if="msg.model" class="thinking-model-badge">{{ msg.model }}</span>
                  <span v-if="msg.phase" class="thinking-phase-tag">{{ msg.phase }}</span>
                  <span v-if="msg.streaming" class="thinking-streaming-indicator">
                    <span class="thinking-streaming-dot"></span>
                    生成中
                  </span>
                  <span class="thinking-item-time">{{ formatTime(msg.timestamp) }}</span>
                </div>
                <div class="thinking-item-message">{{ msg.message }}</div>
              </div>
            </div>
          </div>
        </div>
      </div>

      <!-- Execution Steps -->
      <div v-if="executionSteps && executionSteps.length > 0" class="merged-section">
        <div
          class="merged-section-header"
          role="button"
          tabindex="0"
          :aria-expanded="mergedExpanded.steps"
          aria-label="展开或收起执行步骤"
          @click="toggleMerged('steps')"
          @keydown.enter.self.prevent="toggleMerged('steps')"
          @keydown.space.self.prevent="toggleMerged('steps')"
        >
          <div class="merged-header-left">
            <span class="merged-dot steps-dot-bg"></span>
            <span class="merged-title">执行步骤</span>
            <span class="merged-count">{{ executionSteps.length }}</span>
          </div>
          <div class="merged-header-right">
            <button class="merged-clear-btn" @click.stop="$emit('clear-steps')">清空</button>
            <svg class="merged-expand-icon" :class="{ rotated: mergedExpanded.steps }" viewBox="0 0 20 20" fill="currentColor">
              <path fill-rule="evenodd" d="M5.293 7.293a1 1 0 011.414 0L10 10.586l3.293-3.293a1 1 0 111.414 1.414l-4 4a1 1 0 01-1.414 0l-4-4a1 1 0 010-1.414z" clip-rule="evenodd"/>
            </svg>
          </div>
        </div>
        <div v-if="mergedExpanded.steps" class="merged-section-body">
          <div class="steps-list-merged">
            <div v-for="(detail, index) in executionSteps" :key="index" class="step-item-merged">
              <div class="step-num">{{ index + 1 }}</div>
              <div class="step-item-content">
                <div class="step-cat">{{ detail.category }}</div>
                <div class="step-desc">{{ detail.description }}</div>
              </div>
              <div class="step-item-time">{{ formatTime(detail.timestamp) }}</div>
            </div>
          </div>
        </div>
      </div>

      <!-- Logs -->
      <div v-if="logs && logs.length > 0" class="merged-section">
        <div
          class="merged-section-header"
          role="button"
          tabindex="0"
          :aria-expanded="mergedExpanded.logs"
          aria-label="展开或收起消息日志"
          @click="toggleMerged('logs')"
          @keydown.enter.self.prevent="toggleMerged('logs')"
          @keydown.space.self.prevent="toggleMerged('logs')"
        >
          <div class="merged-header-left">
            <span class="merged-dot logs-dot-bg"></span>
            <span class="merged-title">消息日志</span>
            <span class="merged-count">{{ logs.length }}</span>
          </div>
          <div class="merged-header-right">
            <button class="merged-clear-btn" @click.stop="$emit('clear-logs')">清空</button>
            <svg class="merged-expand-icon" :class="{ rotated: mergedExpanded.logs }" viewBox="0 0 20 20" fill="currentColor">
              <path fill-rule="evenodd" d="M5.293 7.293a1 1 0 011.414 0L10 10.586l3.293-3.293a1 1 0 111.414 1.414l-4 4a1 1 0 01-1.414 0l-4-4a1 1 0 010-1.414z" clip-rule="evenodd"/>
            </svg>
          </div>
        </div>
        <div v-if="mergedExpanded.logs" class="merged-section-body">
          <div ref="logsContainerRef" class="logs-container-merged">
            <div v-for="(log, index) in logs" :key="index" class="log-item-merged" :class="`log-${log.level}`">
              <span class="log-level-badge">{{ log.level.toUpperCase() }}</span>
              <span class="log-time">{{ formatTime(log.timestamp) }}</span>
              <span class="log-msg">{{ log.message }}</span>
            </div>
          </div>
        </div>
      </div>
    </div>

    <!-- Test Results -->
    <div v-if="testResults" class="info-section test-results-section">
      <div class="section-header">
        <span class="section-icon" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
            <path d="M9 3h6M10 3v6l-5 9a2 2 0 0 0 1.8 3h10.4A2 2 0 0 0 19 18l-5-9V3" />
            <path d="M7.5 14h9" />
          </svg>
        </span>
        <span class="section-title">测试结果</span>
      </div>
      <div class="section-body">
        <div class="stats-grid">
          <div class="stat-item stat-passed">
            <span class="stat-value">{{ testResults.passed }}</span>
            <span class="stat-label">通过</span>
          </div>
          <div class="stat-item stat-failed">
            <span class="stat-value">{{ testResults.failed }}</span>
            <span class="stat-label">失败</span>
          </div>
          <div class="stat-item stat-skipped">
            <span class="stat-value">{{ testResults.skipped }}</span>
            <span class="stat-label">跳过</span>
          </div>
          <div v-if="testResults.coverage" class="stat-item stat-coverage">
            <span class="stat-value">{{ testResults.coverage }}%</span>
            <span class="stat-label">覆盖率</span>
          </div>
        </div>
        <div v-if="testResults.duration" class="duration-info">
          耗时：{{ formatDuration(testResults.duration) }}
        </div>
      </div>
    </div>

    <!-- Validation Results -->
    <div v-if="validationResults" class="info-section validation-results-section">
      <div class="section-header">
        <span class="section-icon" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
            <circle cx="12" cy="12" r="9" />
            <path d="m8 12 2.5 2.5L16 9" />
          </svg>
        </span>
        <span class="section-title">验证结果</span>
      </div>
      <div class="section-body">
        <div class="validation-status" :class="validationStatusClass">
          {{ validationStatusText }}
        </div>
        <div v-if="validationResults.checks && validationResults.checks.length > 0" class="checks-list">
          <div v-for="(check, idx) in validationResults.checks" :key="idx" class="check-item" :class="checkClass(check)">
            <span class="check-icon">{{ checkIcon(check) }}</span>
            <span class="check-name">{{ check.name }}</span>
            <span v-if="check.message" class="check-message">{{ check.message }}</span>
          </div>
        </div>
        <div v-if="validationResults.issues && validationResults.issues.length > 0" class="issues-summary">
          {{ validationResults.issues.length }} 个问题需要修复
        </div>
      </div>
    </div>

    <!-- Empty state -->
    <div v-if="!stages?.length && !activityItems.length && !executionSteps.length && !logs.length && !decisions.length && !testResults && !validationResults" class="empty-state">
      <div class="empty-icon">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" width="48" height="48">
          <path d="M14.752 11.168l-3.197-2.132A1 1 0 0010 9.87v4.263a1 1 0 001.555.832l3.197-2.132a1 1 0 000-1.664z"/>
          <path d="M21 12a9 9 0 11-18 0 9 9 0 0118 0z"/>
        </svg>
      </div>
      <span class="empty-eyebrow">Agent 工作台</span>
      <h2 class="empty-title">从一个想法，开始构建</h2>
      <p class="empty-text">描述目标、使用场景和技术偏好，在这里跟进每一步执行。</p>
      <ol class="empty-guide">
        <li><span>01</span><strong>描述需求</strong><small>明确想做什么</small></li>
        <li><span>02</span><strong>跟进执行</strong><small>查看进度与决策</small></li>
        <li><span>03</span><strong>查看产物</strong><small>预览和下载文件</small></li>
      </ol>
      <div v-if="recentProjects.length > 0" class="recent-projects">
        <div class="recent-projects-header">
          <span>最近项目</span>
          <small>继续上次的进度</small>
        </div>
        <div class="recent-projects-grid">
          <button
            v-for="project in recentProjects"
            :key="project.id"
            type="button"
            class="recent-project"
            @click="$emit('open-project', project.id)"
          >
            <span class="recent-project-icon" aria-hidden="true">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
                <path d="M4 5a2 2 0 0 1 2-2h5l2 3h5a2 2 0 0 1 2 2v11a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V5z" />
              </svg>
            </span>
            <span class="recent-project-copy">
              <strong>{{ projectTitle(project) }}</strong>
              <small>{{ project.filesCount || 0 }} 个文件 · {{ projectTime(project.timestamp) }}</small>
            </span>
            <svg class="recent-project-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">
              <path d="m9 18 6-6-6-6" />
            </svg>
          </button>
        </div>
      </div>
    </div>
  </div>
</template>

<script setup>
import { reactive, ref, nextTick, watch, computed } from 'vue'

const props = defineProps({
  stages: { type: Array, required: true },
  overallProgress: { type: Number, required: true },
  eta: { type: String, default: '' },
  decisions: { type: Array, required: true },
  decisionAnswers: { type: Object, required: true },
  thinkingMessages: { type: Array, default: () => [] },
  executionSteps: { type: Array, default: () => [] },
  logs: { type: Array, default: () => [] },
  testResults: { type: Object, default: null },
  validationResults: { type: Object, default: null },
  generatedFiles: { type: Array, default: () => [] },
  toolEvents: { type: Array, default: () => [] },
  pipelineMode: { type: Object, default: null },
  recentProjects: { type: Array, default: () => [] }
})

defineEmits(['select-decision', 'use-default', 'submit-decision', 'clear-thinking', 'clear-steps', 'clear-logs', 'select-file', 'open-project'])

const expandedStages = reactive({})
const mergedExpanded = reactive({ thinking: true, steps: false, logs: false })
const logsContainerRef = ref(null)
const activityRef = ref(null)

function eventTime(ts) {
  if (ts == null || ts === '') return 0
  const numeric = Number(ts)
  if (!Number.isFinite(numeric) || numeric <= 0) return 0
  return numeric < 1e12 ? numeric * 1000 : numeric
}

const activityItems = computed(() => {
  const items = []
  if (props.pipelineMode) {
    items.push({
      kind: 'mode',
      ts: eventTime(props.pipelineMode.timestamp),
      key: 'pipeline-mode',
      data: props.pipelineMode
    })
  }
  ;(props.thinkingMessages || []).forEach((msg, index) => {
    items.push({
      kind: 'thinking',
      ts: eventTime(msg.timestamp),
      key: `thinking-${index}-${msg.agent || ''}`,
      data: msg
    })
  })
  ;(props.generatedFiles || []).forEach((file, index) => {
    items.push({
      kind: 'file',
      ts: eventTime(file.timestamp),
      key: `file-${file.path || index}`,
      data: file
    })
  })
  ;(props.toolEvents || []).forEach((event, index) => {
    items.push({
      kind: 'tool',
      ts: eventTime(event.timestamp),
      key: event.id || `tool-${index}`,
      data: event
    })
  })
  items.sort((a, b) => a.ts - b.ts)
  return items
})

const validationStatusText = computed(() => {
  const result = props.validationResults
  if (!result) return ''
  const staticPassed = result.staticPassed ?? result.static_passed
  if (!result.passed && staticPassed !== true) return '存在问题'
  if (result.runtimeVerified === false) return '静态校验通过 · 测试未运行'
  if (result.status === 'partial') return '部分验证未执行'
  return '全部通过'
})

const completedStageCount = computed(() => (props.stages || []).filter(stage => stage.status === 'completed').length)
const allStagesCompleted = computed(() => (props.stages?.length || 0) > 0 && completedStageCount.value === props.stages.length)
// 阶段未全部完成时不显示 100%，避免百分比与「N / M」并存时自相矛盾。
const displayProgress = computed(() => allStagesCompleted.value ? 100 : Math.min(99, Math.round(props.overallProgress)))

const validationStatusClass = computed(() => {
  const result = props.validationResults
  if (!result) return ''
  const staticPassed = result.staticPassed ?? result.static_passed
  if (!result.passed && staticPassed !== true) return 'failed'
  if (result.runtimeVerified === false || result.status === 'partial') return 'partial'
  return 'passed'
})

function checkClass(check) {
  if (check.status === 'skipped') return 'check-skipped'
  return check.passed ? 'check-passed' : 'check-failed'
}

function checkIcon(check) {
  if (check.status === 'skipped') return '–'
  return check.passed ? '✓' : '✗'
}

function paramText(params) {
  if (!params || typeof params !== 'object') return ''
  return Object.entries(params)
    .map(([key, value]) => `${key}: ${value}`)
    .join('  ')
}

function filePreview(content) {
  if (!content) return ''
  const lines = String(content).split('\n')
  const preview = lines.slice(0, 8).join('\n')
  return lines.length > 8 ? `${preview}\n...` : preview
}

function toggleStage(id) {
  expandedStages[id] = !expandedStages[id]
}

function toggleMerged(key) {
  mergedExpanded[key] = !mergedExpanded[key]
}

function statusText(status) {
  return { completed: '完成', running: '执行中', pending: '等待', failed: '失败' }[status] || status
}

function formatTime(ts) {
  if (!ts) return ''
  const numeric = Number(ts)
  const millis = Number.isFinite(numeric) && numeric > 0 && numeric < 1e12 ? numeric * 1000 : numeric
  return new Date(millis || ts).toLocaleTimeString()
}

function projectTitle(project) {
  const text = String(project?.prompt || project?.requirement || '').trim()
  if (text) return text.length > 24 ? `${text.slice(0, 24)}...` : text
  return { create: '新建项目', modify: '修改项目', history: '历史项目' }[project?.mode] || '未命名项目'
}

function projectTime(timestamp) {
  if (!timestamp) return ''
  const diff = Date.now() - Number(timestamp)
  if (diff < 60000) return '刚刚'
  if (diff < 3600000) return `${Math.floor(diff / 60000)} 分钟前`
  if (diff < 86400000) return `${Math.floor(diff / 3600000)} 小时前`
  return new Date(Number(timestamp)).toLocaleDateString()
}

function formatDuration(seconds) {
  if (!seconds) return '0 秒'
  if (seconds < 60) return `${seconds.toFixed(1)} 秒`
  const mins = Math.floor(seconds / 60)
  const secs = Math.round(seconds % 60)
  return mins > 0 ? `${mins} 分 ${secs} 秒` : `${secs} 秒`
}

watch(() => props.logs?.length, () => {
  nextTick(() => {
    if (logsContainerRef.value) {
      logsContainerRef.value.scrollTop = logsContainerRef.value.scrollHeight
    }
  })
})

watch(
  () => [
    activityItems.value.length,
    props.thinkingMessages.at(-1)?.message?.length || 0
  ],
  () => {
    nextTick(() => {
      if (activityRef.value) {
        activityRef.value.scrollTop = activityRef.value.scrollHeight
      }
    })
  }
)
</script>

<style scoped>
.agent-workspace {
  display: flex;
  flex-direction: column;
  gap: 16px;
  overflow-y: auto;
  padding: 16px;
  min-width: 0;
  min-height: 0;
  scrollbar-gutter: stable;
  overflow-wrap: anywhere;
}
.agent-workspace > * { flex-shrink: 0; }

.activity-stream {
  display: flex;
  flex-direction: column;
  gap: 10px;
  max-height: min(70vh, 760px);
  overflow-y: auto;
  padding: 14px;
  background: var(--bg-primary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-dialog);
}
.activity-head {
  display: flex;
  align-items: baseline;
  gap: 8px;
  padding-bottom: 4px;
}
.activity-title {
  font-size: 14px;
  font-weight: 650;
  color: var(--text-primary);
}
.activity-count {
  font-size: 12px;
  color: var(--text-tertiary);
}
.activity-card {
  border: 1px solid var(--border-color);
  border-radius: var(--radius-card);
  background: var(--bg-secondary);
  overflow: hidden;
}
.activity-thinking { border-left: 3px solid var(--primary); }
.activity-tool { border-left: 3px solid #c27a2b; }
.activity-file { border-left: 3px solid var(--success); }
.activity-mode { border-left: 3px solid #5b7c99; }
.activity-body {
  display: block;
  width: 100%;
  padding: 10px 12px;
  text-align: left;
  background: transparent;
  border: 0;
  color: inherit;
}
.file-card { cursor: pointer; }
.file-card:hover { background: color-mix(in srgb, var(--bg-tertiary), transparent 40%); }
.activity-meta {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  align-items: center;
  margin-bottom: 6px;
}
.activity-kind {
  font-size: 12px;
  font-weight: 700;
  letter-spacing: 0.06em;
  padding: 1px 6px;
  border-radius: var(--radius-pill);
  background: var(--bg-tertiary);
  color: var(--text-secondary);
}
.activity-text {
  margin: 0;
  font-size: 13px;
  line-height: 1.65;
  white-space: pre-wrap;
  word-break: break-word;
  color: var(--text-secondary);
  font-family: inherit;
}
.file-preview {
  max-height: 160px;
  overflow: auto;
  font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  font-size: 12px;
}
.file-path { font-size: 13px; font-weight: 600; color: var(--text-primary); }
.file-stat { font-size: 12px; color: var(--text-tertiary); }
.tool-name { font-size: 13px; font-weight: 650; color: var(--text-primary); }
.tool-status { font-size: 12px; color: var(--text-tertiary); }
.tool-status.status-running { color: var(--primary); }
.tool-status.status-done { color: var(--success); }
.tool-params, .tool-result {
  font-size: 12px;
  color: var(--text-secondary);
  line-height: 1.5;
}
.progress-bar-section {
  padding: 18px;
  background: var(--bg-primary);
  border-radius: var(--radius-dialog);
  border: 1px solid var(--border-color);
}
.progress-meta {
  display: flex;
  justify-content: space-between;
  align-items: center;
  margin-bottom: 8px;
  font-size: 12px;
}
.progress-label { color: var(--text-primary); font-size: 15px; font-weight: 600; }
.progress-label small { display: block; margin-top: 5px; font-size: 12px; font-weight: 400; color: var(--text-secondary); }
.progress-value { color: var(--primary); font-size: 26px; font-weight: 600; font-variant-numeric: tabular-nums; }
.progress-meta { flex-wrap: wrap; gap: 8px; }
.progress-eta { color: var(--text-tertiary); }
.progress-track {
  height: 6px;
  background: var(--bg-tertiary);
  border-radius: var(--radius-control);
  overflow: hidden;
}
.progress-fill {
  height: 100%;
  background: var(--primary);
  border-radius: var(--radius-control);
  transition: width 200ms ease;
}

/* Timeline */
.timeline {
  display: flex;
  flex-direction: column;
  gap: 4px;
}
.timeline-item {
  display: grid;
  grid-template-columns: 20px minmax(0, 1fr);
  gap: 8px 12px;
}
.timeline-connector {
  display: flex;
  flex-direction: column;
  align-items: center;
  width: 20px;
  flex-shrink: 0;
}
.timeline-dot {
  width: 20px;
  height: 20px;
  display: flex;
  align-items: center;
  justify-content: center;
}
.dot-icon { width: 14px; height: 14px; }
.dot-pulse {
  width: 10px;
  height: 10px;
  border-radius: 50%;
  background: var(--primary);
  animation: pulse 1.5s infinite;
}
@keyframes pulse {
  0%, 100% { transform: scale(1); opacity: 1; }
  50% { transform: scale(1.3); opacity: 0.6; }
}
.dot-empty {
  width: 10px;
  height: 10px;
  border-radius: 50%;
  background: var(--bg-tertiary);
  border: 2px solid var(--border-color);
}
.timeline-line {
  flex: 1;
  width: 2px;
  background: var(--border-color);
  min-height: 16px;
}
.timeline-body {
  flex: 1;
  padding: 12px 14px;
  background: var(--bg-secondary);
  border-radius: var(--radius-control);
  border: 1px solid var(--border-color);
  min-width: 0;
  transition: all 150ms;
}
.timeline-body:hover { border-color: var(--primary); }
.stage-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  gap: 10px;
  width: 100%;
  border: 0;
  padding: 0;
  background: transparent;
  font: inherit;
  text-align: left;
  cursor: pointer;
}
.stage-header:disabled { cursor: default; opacity: 1; }
.stage-header:focus-visible { outline: 2px solid var(--primary); outline-offset: 5px; border-radius: var(--radius-control); }
.status-running .timeline-body { border-color: var(--primary); background: color-mix(in srgb, var(--primary) 5%, var(--bg-primary)); }
.stage-name { font-size: 14px; font-weight: 500; color: var(--text-primary); }
.stage-right { display: flex; align-items: center; gap: 8px; }
.stage-progress { font-size: 12px; color: var(--primary); font-weight: 600; }
.stage-status-tag {
  font-size: 12px;
  padding: 2px 6px;
  border-radius: var(--radius-control);
  font-weight: 500;
  white-space: nowrap;
}
.tag-completed { background: color-mix(in srgb, var(--success), transparent 90%); color: var(--success); }
.tag-running { background: color-mix(in srgb, var(--primary), transparent 90%); color: var(--primary); }
.tag-pending { background: var(--bg-tertiary); color: var(--text-tertiary); }
.tag-failed { background: color-mix(in srgb, var(--danger), transparent 90%); color: var(--danger); }
.expand-icon {
  width: 16px;
  height: 16px;
  color: var(--text-tertiary);
  transition: transform 150ms;
}
.expand-icon.rotated { transform: rotate(180deg); }
.stage-progress-bar {
  margin-top: 6px;
  height: 3px;
  background: var(--bg-tertiary);
  border-radius: var(--radius-control);
  overflow: hidden;
}
.stage-progress-fill {
  height: 100%;
  background: var(--primary);
  border-radius: var(--radius-control);
  transition: width 200ms ease;
}

/* Thinking panel */
.thinking-panel {
  grid-column: 2;
  min-width: 0;
  margin-top: 4px;
  padding: 8px 12px;
  background: var(--bg-primary);
  border-radius: var(--radius-control);
  border: 1px solid var(--border-color);
}
.thinking-entry { padding: 6px 0; }
.thinking-entry + .thinking-entry { border-top: 1px solid var(--border-color); }
.thinking-header {
  display: flex;
  gap: 8px;
  align-items: center;
  margin-bottom: 4px;
}
.thinking-agent { font-size: 12px; font-weight: 600; color: var(--primary); }
.thinking-model { font-size: 12px; color: var(--text-tertiary); background: var(--bg-secondary); padding: 1px 4px; border-radius: var(--radius-control); }
.thinking-time { font-size: 12px; color: var(--text-tertiary); margin-left: auto; }
.thinking-body { font-size: 13px; color: var(--text-secondary); line-height: 1.7; white-space: pre-wrap; }

/* Decisions */
.decisions-panel {
  padding: 16px;
  background: color-mix(in srgb, var(--warning), transparent 95%);
  border: 1px solid color-mix(in srgb, var(--warning), transparent 80%);
  border-radius: var(--radius-card);
}
.decisions-title {
  display: flex;
  justify-content: space-between;
  align-items: center;
  margin-bottom: 12px;
  font-size: 14px;
  font-weight: 600;
  color: var(--text-primary);
}
.decisions-count {
  font-size: 12px;
  padding: 2px 8px;
  background: var(--warning);
  color: white;
  border-radius: var(--radius-card);
}
.decision-card {
  padding: 12px;
  background: var(--bg-primary);
  border-radius: var(--radius-control);
  border: 1px solid var(--border-color);
}
.decision-card + .decision-card { margin-top: 8px; }
.decision-question { font-size: 13px; font-weight: 500; color: var(--text-primary); margin-bottom: 4px; }
.decision-context { font-size: 12px; color: var(--text-secondary); margin-bottom: 10px; }
.decision-options {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-bottom: 10px;
}
.decision-btn {
  padding: 6px 10px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: transparent;
  cursor: pointer;
  transition: all 150ms;
  text-align: left;
}
.decision-btn:hover { border-color: var(--primary); }
.decision-btn.active { border-color: var(--primary); background: color-mix(in srgb, var(--primary), transparent 90%); }
.option-label { display: block; font-size: 12px; font-weight: 500; color: var(--text-primary); }
.option-desc { font-size: 12px; color: var(--text-tertiary); }
.decision-actions {
  display: flex;
  gap: 8px;
  justify-content: flex-end;
}
.btn-decision {
  padding: 6px 12px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  font-size: 12px;
  cursor: pointer;
  transition: all 150ms;
}
.btn-decision-secondary { background: transparent; color: var(--text-secondary); }
.btn-decision-secondary:hover { background: var(--bg-secondary); }
.btn-decision-primary { background: var(--primary); color: white; border-color: var(--primary); }
.btn-decision-primary:hover { background: var(--primary-hover); }

/* Merged sections */
.merged-sections {
  display: flex;
  flex-direction: column;
  gap: 8px;
}
.merged-section {
  border: 1px solid var(--border-color);
  border-radius: var(--radius-card);
  overflow: hidden;
}
.merged-section-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 10px 14px;
  background: var(--bg-secondary);
  cursor: pointer;
}
.merged-section-header:focus-visible {
  outline: 2px solid var(--primary);
  outline-offset: -2px;
}
.merged-header-left { display: flex; align-items: center; gap: 8px; }
.merged-dot { width: 8px; height: 8px; border-radius: 50%; }
.thinking-dot-bg { background: var(--primary); }
.steps-dot-bg { background: var(--success); }
.logs-dot-bg { background: var(--warning); }
.merged-title { font-size: 13px; font-weight: 500; color: var(--text-primary); }
.merged-count {
  font-size: 12px;
  padding: 1px 6px;
  background: var(--bg-tertiary);
  color: var(--text-tertiary);
  border-radius: var(--radius-control);
}
.merged-header-right { display: flex; align-items: center; gap: 6px; }
.merged-clear-btn {
  padding: 2px 8px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  font-size: 12px;
  background: transparent;
  color: var(--text-tertiary);
  cursor: pointer;
  transition: all 150ms;
}
.merged-clear-btn:hover { background: var(--bg-secondary); color: var(--text-primary); }
.merged-expand-icon {
  width: 16px;
  height: 16px;
  color: var(--text-tertiary);
  transition: transform 150ms;
}
.merged-expand-icon.rotated { transform: rotate(180deg); }
.merged-section-body {
  padding: 12px 14px;
  max-height: 300px;
  overflow-y: auto;
}

/* Thinking timeline */
.thinking-timeline-merged {
  display: flex;
  flex-direction: column;
  gap: 8px;
}
.thinking-item-merged {
  display: flex;
  gap: 10px;
}
.thinking-item-dot {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  background: var(--primary);
  margin-top: 5px;
  flex-shrink: 0;
}
.thinking-item-content { flex: 1; min-width: 0; }
.thinking-item-meta {
  display: flex;
  gap: 6px;
  align-items: center;
  margin-bottom: 2px;
  flex-wrap: wrap;
}
.thinking-agent-name { font-size: 12px; font-weight: 600; color: var(--primary); }
.thinking-model-badge { font-size: 12px; padding: 1px 4px; background: var(--bg-tertiary); border-radius: var(--radius-control); color: var(--text-tertiary); }
.thinking-phase-tag { font-size: 12px; padding: 1px 4px; background: color-mix(in srgb, var(--success), transparent 90%); border-radius: var(--radius-control); color: var(--success); }
.thinking-streaming-indicator { font-size: 12px; padding: 1px 6px; background: color-mix(in srgb, var(--primary), transparent 90%); border-radius: var(--radius-control); color: var(--primary); display: inline-flex; align-items: center; gap: 4px; }
.thinking-streaming-dot { width: 6px; height: 6px; border-radius: 50%; background: var(--primary); animation: thinking-blink 1s ease-in-out infinite; }
@keyframes thinking-blink { 0%, 100% { opacity: 0.3; } 50% { opacity: 1; } }
.thinking-item-time { font-size: 12px; color: var(--text-tertiary); margin-left: auto; }
.thinking-item-message { font-size: 13px; color: var(--text-secondary); line-height: 1.7; white-space: pre-wrap; }

/* Steps list */
.steps-list-merged {
  display: flex;
  flex-direction: column;
  gap: 6px;
}
.step-item-merged {
  display: flex;
  gap: 10px;
  align-items: flex-start;
}
.step-num {
  width: 20px;
  height: 20px;
  display: flex;
  align-items: center;
  justify-content: center;
  font-size: 12px;
  font-weight: 600;
  background: color-mix(in srgb, var(--success), transparent 90%);
  color: var(--success);
  border-radius: 50%;
  flex-shrink: 0;
}
.step-item-content { flex: 1; min-width: 0; }
.step-cat { font-size: 12px; color: var(--text-tertiary); margin-bottom: 1px; }
.step-desc { font-size: 13px; color: var(--text-secondary); line-height: 1.7; }
.step-item-time { font-size: 12px; color: var(--text-tertiary); white-space: nowrap; }

/* Logs */
.logs-container-merged {
  display: flex;
  flex-direction: column;
  gap: 4px;
}
.log-item-merged {
  display: flex;
  gap: 8px;
  align-items: center;
  padding: 4px 8px;
  border-radius: var(--radius-control);
  font-size: 12px;
}
.log-info { background: color-mix(in srgb, var(--primary), transparent 95%); }
.log-success { background: color-mix(in srgb, var(--success), transparent 95%); }
.log-warning { background: color-mix(in srgb, var(--warning), transparent 95%); }
.log-error { background: color-mix(in srgb, var(--danger), transparent 95%); }
.log-level-badge {
  font-size: 12px;
  font-weight: 600;
  padding: 1px 4px;
  border-radius: var(--radius-control);
  min-width: 32px;
  text-align: center;
}
.log-info .log-level-badge { background: color-mix(in srgb, var(--primary), transparent 80%); color: var(--primary); }
.log-success .log-level-badge { background: color-mix(in srgb, var(--success), transparent 80%); color: var(--success); }
.log-warning .log-level-badge { background: color-mix(in srgb, var(--warning), transparent 80%); color: var(--warning); }
.log-error .log-level-badge { background: color-mix(in srgb, var(--danger), transparent 80%); color: var(--danger); }
.log-time { font-size: 12px; color: var(--text-tertiary); white-space: nowrap; }
.log-msg { color: var(--text-secondary); flex: 1; min-width: 0; white-space: pre-wrap; overflow-wrap: anywhere; line-height: 1.6; }

/* Info sections */
.info-section {
  border: 1px solid var(--border-color);
  border-radius: var(--radius-card);
  overflow: hidden;
}
.section-header {
  display: flex;
  align-items: center;
  gap: 8px;
  padding: 10px 14px;
  background: var(--bg-secondary);
  border-bottom: 1px solid var(--border-color);
}
.section-icon { display: inline-flex; flex-shrink: 0; color: var(--text-secondary); }
.section-icon svg { width: 16px; height: 16px; }
.section-title { font-size: 13px; font-weight: 500; color: var(--text-primary); }
.section-body { padding: 12px 14px; }

/* Stats grid */
.stats-grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(80px, 1fr));
  gap: 8px;
}
.stat-item {
  display: flex;
  flex-direction: column;
  align-items: center;
  padding: 8px;
  background: var(--bg-secondary);
  border-radius: var(--radius-control);
}
.stat-value { font-size: 18px; font-weight: 700; }
.stat-label { font-size: 12px; color: var(--text-tertiary); margin-top: 2px; }
.stat-passed .stat-value { color: var(--success); }
.stat-failed .stat-value { color: var(--danger); }
.stat-skipped .stat-value { color: var(--warning); }
.stat-coverage .stat-value { color: var(--primary); }
.duration-info { margin-top: 8px; font-size: 12px; color: var(--text-secondary); text-align: center; }

/* Validation */
.validation-status {
  font-size: 14px;
  font-weight: 600;
  text-align: center;
  padding: 8px;
  border-radius: var(--radius-control);
  margin-bottom: 8px;
}
.validation-status.passed { background: color-mix(in srgb, var(--success), transparent 90%); color: var(--success); }
.validation-status.partial { background: color-mix(in srgb, var(--warning, #d97706), transparent 90%); color: var(--warning, #d97706); }
.validation-status.failed { background: color-mix(in srgb, var(--danger), transparent 90%); color: var(--danger); }
.checks-list {
  display: flex;
  flex-direction: column;
  gap: 4px;
}
.check-item {
  display: flex;
  align-items: center;
  gap: 8px;
  padding: 6px 8px;
  border-radius: var(--radius-control);
  font-size: 12px;
}
.check-passed { background: color-mix(in srgb, var(--success), transparent 95%); }
.check-failed { background: color-mix(in srgb, var(--danger), transparent 95%); }
.check-skipped { background: color-mix(in srgb, var(--text-tertiary), transparent 92%); }
.check-icon { font-size: 12px; font-weight: 600; }
.check-passed .check-icon { color: var(--success); }
.check-failed .check-icon { color: var(--danger); }
.check-skipped .check-icon { color: var(--text-tertiary); }
.check-name { color: var(--text-primary); }
.check-message { color: var(--text-tertiary); font-size: 12px; }
.issues-summary { margin-top: 8px; font-size: 12px; color: var(--danger); text-align: center; }

/* Empty state */
.empty-state {
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  padding: 24px 20px;
  color: var(--text-tertiary);
  flex: 1;
  text-align: center;
  max-width: 560px;
  width: 100%;
  margin: auto;
}
.empty-icon { margin-bottom: 12px; color: var(--primary); padding: 10px; border: 1px solid var(--border-color); border-radius: var(--radius-card); background: var(--bg-primary); }
.empty-icon svg { display: block; width: 40px; height: 40px; }
.empty-eyebrow { font-size: 12px; letter-spacing: 0.12em; color: var(--text-secondary); }
.empty-title { font-size: clamp(20px, 2.2vw, 26px); line-height: 32px; font-weight: 600; letter-spacing: -0.03em; margin: 8px 0; color: var(--text-primary); }
.empty-text { font-size: 14px; line-height: 22px; margin: 0; color: var(--text-secondary); }
.empty-guide { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 12px; width: 100%; list-style: none; padding: 14px 0 0; margin: 16px 0 0; border-top: 1px solid var(--border-color); text-align: left; }
.empty-guide li { display: flex; flex-direction: column; gap: 4px; min-width: 0; }
.empty-guide li > span { font-size: 12px; color: var(--primary); font-variant-numeric: tabular-nums; }
.empty-guide strong { font-size: 13px; color: var(--text-primary); font-weight: 500; }
.empty-guide small { font-size: 12px; color: var(--text-secondary); }

.recent-projects {
  width: 100%;
  margin-top: 16px;
  text-align: left;
}
.recent-projects-header {
  display: flex;
  align-items: baseline;
  justify-content: space-between;
  gap: 12px;
  margin-bottom: 8px;
}
.recent-projects-header span {
  font-size: 12px;
  font-weight: 600;
  color: var(--text-primary);
}
.recent-projects-header small {
  font-size: 12px;
  color: var(--text-tertiary);
}
.recent-projects-grid {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 8px;
}
.recent-project {
  display: flex;
  align-items: center;
  gap: 8px;
  min-width: 0;
  min-height: 52px;
  padding: 8px 10px;
  border: 1px solid var(--control-border);
  border-radius: var(--radius-control);
  background: var(--surface-subtle);
  color: var(--text-secondary);
  text-align: left;
  transition: border-color var(--motion-fast), background var(--motion-fast), color var(--motion-fast);
}
.recent-project:hover {
  border-color: var(--control-border-focus);
  background: var(--surface-app);
  color: var(--text-primary);
}
.recent-project-icon {
  display: inline-flex;
  flex-shrink: 0;
  color: var(--primary);
}
.recent-project-icon svg,
.recent-project-arrow {
  width: 16px;
  height: 16px;
}
.recent-project-copy {
  display: flex;
  flex: 1;
  flex-direction: column;
  gap: 2px;
  min-width: 0;
}
.recent-project-copy strong,
.recent-project-copy small {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.recent-project-copy strong {
  font-size: 12px;
  font-weight: 500;
  color: currentColor;
}
.recent-project-copy small {
  font-size: 11px;
  color: var(--text-tertiary);
}
.recent-project-arrow {
  flex-shrink: 0;
  color: var(--text-tertiary);
}
@media (max-width: 600px) {
  .recent-project-arrow { display: none; }
}
@media (max-width: 480px) {
  .empty-state { padding: 8px; justify-content: flex-start; }
  .empty-icon { display: none; }
  .empty-title { margin: 4px 0; font-size: 18px; line-height: 24px; }
  .empty-text { font-size: 12px; line-height: 18px; }
  .empty-guide {
    grid-template-columns: repeat(3, minmax(0, 1fr));
    gap: 6px;
    width: 100%;
    margin-top: 8px;
    padding: 8px 0 0;
  }
  .empty-guide li {
    min-width: 0;
    align-items: flex-start;
    gap: 4px;
    padding: 6px 8px;
    border-radius: var(--radius-control);
    background: var(--surface-subtle);
  }
  .empty-guide strong { font-size: 12px; line-height: 1.3; }
  .empty-guide small { display: none; }
  .recent-projects { margin-top: 10px; }
  .recent-projects-header { margin-bottom: 6px; }
  .recent-projects-header small { display: none; }
  .recent-projects-grid { gap: 6px; }
  .recent-project { min-height: 40px; padding: 6px 8px; }
  .recent-project-icon { display: none; }
  .recent-project-copy small { display: none; }
  .stage-header { flex-wrap: wrap; }
  .thinking-header { flex-wrap: wrap; }
  .progress-eta { flex-basis: 100%; }
  .log-item-merged { flex-wrap: wrap; }
  .log-msg { flex-basis: 100%; }
}
</style>
