<script setup>
  import { computed } from 'vue'

  const props = defineProps({
    item: { type: Object, required: true },
    isActive: { type: Boolean, default: false },
    searchKeyword: { type: String, default: '' }
  })

  const emit = defineEmits(['select', 'delete'])

  const titleText = computed(() => {
    const text = String(props.item.title || props.item.prompt || '').replace(/\s+/g, ' ').trim()
    if (!text) return '未命名会话'

    const firstSentence = text.match(/^[^。！？!?]+[。！？!?]?/)?.[0] || text
    const maxLength = 36
    return firstSentence.length > maxLength
      ? `${firstSentence.slice(0, maxLength)}…`
      : firstSentence
  })

  const timeText = computed(() => {
    const value = props.item.created_at || props.item.timestamp
    if (!value) return ''

    const date = new Date(value)
    if (Number.isNaN(date.getTime())) return ''

    const pad = number => String(number).padStart(2, '0')
    const now = new Date()
    const day = `${pad(date.getMonth() + 1)}-${pad(date.getDate())}`
    if (date.getFullYear() !== now.getFullYear()) {
      return `${date.getFullYear()}-${day}`
    }
    return `${day} ${pad(date.getHours())}:${pad(date.getMinutes())}`
  })

  const titleParts = computed(() => {
    const text = titleText.value
    const keyword = props.searchKeyword.trim()
    if (!keyword) return [{ text, highlighted: false }]

    const regex = new RegExp(keyword.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'gi')
    const parts = []
    let lastIndex = 0
    let match

    while ((match = regex.exec(text)) !== null) {
      if (match.index > lastIndex) {
        parts.push({ text: text.slice(lastIndex, match.index), highlighted: false })
      }
      parts.push({ text: match[0], highlighted: true })
      lastIndex = match.index + match[0].length
    }

    if (lastIndex < text.length) {
      parts.push({ text: text.slice(lastIndex), highlighted: false })
    }

    return parts.length ? parts : [{ text, highlighted: false }]
  })

  function handleClick() {
    emit('select', props.item)
  }

  function handleDelete(event) {
    event.stopPropagation()
    emit('delete', props.item)
  }
</script>

<template>
  <li
    class="history-item"
    :class="{ active: isActive }"
    :title="item.title || item.prompt || '未命名会话'"
    @click="handleClick"
  >
    <span class="icon-svg-sm">
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
        <path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"></path>
      </svg>
    </span>
    <span class="item-copy">
      <span class="item-text">
        <template v-for="(part, index) in titleParts" :key="`${part.text}-${index}`">
          <mark v-if="part.highlighted">{{ part.text }}</mark>
          <template v-else>{{ part.text }}</template>
        </template>
      </span>
      <time v-if="timeText" class="item-time" :datetime="item.created_at || item.timestamp">{{ timeText }}</time>
    </span>
    <button
      class="delete-btn"
      aria-label="删除会话"
      title="删除会话"
      @click="handleDelete"
    >
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
        <polyline points="3 6 5 6 21 6"></polyline>
        <path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6m3 0V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"></path>
        <line x1="10" y1="11" x2="10" y2="17"></line>
        <line x1="14" y1="11" x2="14" y2="17"></line>
      </svg>
    </button>
  </li>
</template>

<style scoped>
  li.history-item {
    position: relative;
    display: flex;
    align-items: center;
    gap: 8px;
    height: 100%;
    box-sizing: border-box;
    padding: 5px 32px 5px 10px;
    margin-bottom: 0;
    overflow: hidden;
    cursor: pointer;
  }

  .icon-svg-sm {
    width: 16px;
    height: 16px;
    flex: 0 0 auto;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    opacity: 0.8;
  }

  .icon-svg-sm svg {
    width: 16px;
    height: 16px;
  }

  .item-copy {
    flex: 1;
    min-width: 0;
    display: flex;
    flex-direction: column;
    gap: 1px;
  }

  .item-text {
    display: block;
    overflow: hidden;
    font-size: 13px;
    font-weight: 500;
    line-height: 1.3;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .item-time {
    color: var(--text-secondary);
    font-size: 12px;
    line-height: 1.2;
    opacity: 0.75;
    white-space: nowrap;
  }

  mark {
    padding: 0 2px;
    border-radius: var(--radius-control);
    background: var(--color-warning-100, #fde68a);
    color: var(--text-primary);
    font-weight: 700;
  }

  .delete-btn {
    position: absolute;
    right: 8px;
    top: 50%;
    transform: translateY(-50%);
    opacity: 0;
    background: transparent;
    border: none;
    cursor: pointer;
    padding: 4px;
    border-radius: var(--radius-control);
    color: var(--text-secondary);
    transition: all 150ms;
  }

  .delete-btn:hover {
    background: var(--bg-hover);
    color: var(--error);
  }

  .delete-btn svg {
    width: 14px;
    height: 14px;
  }

  .history-item:hover .delete-btn {
    opacity: 1;
  }

  .history-item.active .delete-btn {
    opacity: 1;
  }
</style>
