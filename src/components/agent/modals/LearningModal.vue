<template>
  <Teleport to="body">
    <div v-if="modelValue" class="modal-overlay" @click.self="$emit('update:modelValue', false)">
      <div class="modal-content"><div class="modal-header"><h3>学习反馈</h3><button class="modal-close" @click="$emit('update:modelValue', false)"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18" /><line x1="6" y1="6" x2="18" y2="18" /></svg></button></div>
        <div class="modal-body">
          <div v-if="hasStats" class="learning-stats-grid">
            <div class="learning-stat-card"><div class="learning-stat-label">学习模式</div><div class="learning-stat-value">{{ learningStats.learned_patterns || 0 }}</div></div>
            <div class="learning-stat-card"><div class="learning-stat-label">累计修复</div><div class="learning-stat-value">{{ learningStats.total_fixes_recorded || 0 }}</div></div>
            <div class="learning-stat-card"><div class="learning-stat-label">会话记录</div><div class="learning-stat-value">{{ learningStats.total_sessions || 0 }}</div></div>
            <div class="learning-stat-card"><div class="learning-stat-label">成功率</div><div class="learning-stat-value perf-success">{{ successRateText }}</div></div>
          </div>
          <p v-if="hasStats" class="learning-source-note">{{ sourceNote }}</p>
          <div v-if="!hasStats" class="empty-learning"><p>暂无学习数据</p></div>
          <div v-if="learningStats.top_errors?.length" class="learning-errors-section">
            <h4>高频错误</h4>
            <div class="learning-errors-list">
              <div v-for="(item, index) in learningStats.top_errors" :key="index" class="learning-error-item">
                <span class="learning-error-message" :title="item.error_message">{{ item.error_message }}</span>
                <span class="learning-error-meta">{{ item.frequency }} 次 · 成功率 {{ Math.round((item.success_rate || 0) * 100) }}%</span>
              </div>
            </div>
          </div>
          <p v-if="learningStats.test_fixture_patterns" class="learning-fixture-note">
            已排除 {{ learningStats.test_fixture_patterns }} 个测试夹具模式（{{ learningStats.test_fixture_fixes }} 次），不参与推荐。
          </p>
        </div>
      </div>
    </div>
  </Teleport>
</template>

<script setup>
import { computed } from 'vue'

const props = defineProps({ modelValue: Boolean, learningStats: { type: Object, required: true } })
defineEmits(['update:modelValue'])

const hasStats = computed(() => (props.learningStats.total_fixes_recorded || 0) > 0)
const successRateText = computed(() => {
  if (props.learningStats.success_rate_source === 'none') return '暂无'
  const rate = props.learningStats.overall_success_rate
  return typeof rate === 'number' ? `${Math.round(rate * 100)}%` : '暂无'
})
const sourceNote = computed(() => {
  if (props.learningStats.success_rate_source === 'none') {
    return '暂无真实修复记录。'
  }
  if (props.learningStats.success_rate_source === 'patterns') {
    return '会话记录仅保留在进程内，重启后为空；当前成功率按历史修复模式的出现频次加权计算。'
  }
  return '成功率按当前进程内记录的修复会话计算。'
})
</script>

<style scoped>
.learning-stats-grid { display: grid; grid-template-columns: repeat(2, 1fr); gap: 12px; }
.learning-stat-card { background: var(--bg-tertiary); padding: 16px; border-radius: var(--radius-control); text-align: center; }
.learning-stat-label { font-size: 12px; color: var(--text-secondary); }
.learning-stat-value { font-size: 24px; font-weight: 800; margin-top: 4px; }
.perf-success { color: var(--success); }
.empty-learning { text-align: center; color: var(--text-secondary); padding: 16px; }
.learning-source-note,
.learning-fixture-note { margin: 12px 0 0; font-size: 12px; color: var(--text-secondary); line-height: 1.6; }
.learning-errors-section { margin-top: 18px; }
.learning-errors-section h4 { margin: 0 0 8px; font-size: 13px; }
.learning-errors-list { display: flex; flex-direction: column; gap: 8px; max-height: 240px; overflow: auto; }
.learning-error-item { display: flex; justify-content: space-between; gap: 12px; padding: 8px 10px; border-radius: var(--radius-control); background: var(--bg-tertiary); }
.learning-error-message {
  font-size: 12px;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  min-width: 0;
}
.learning-error-meta { flex: none; font-size: 12px; color: var(--text-secondary); }
</style>
