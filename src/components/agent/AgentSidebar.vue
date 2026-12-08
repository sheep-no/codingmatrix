<template>
  <div class="agent-sidebar">
    <!-- 会话历史 -->
    <div class="sidebar-section">
      <div class="section-header">
        <span class="section-title">会话历史</span>
        <button class="section-btn" title="新建会话" @click="$emit('new-session')">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="14" height="14"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>
        </button>
      </div>
      <div class="session-list">
        <div
          v-for="session in sessions"
          :key="session.id"
          class="session-item"
          :class="{ active: sessionId === session.id }"
          role="button"
          tabindex="0"
          :aria-current="sessionId === session.id ? 'true' : undefined"
          :aria-label="`切换到会话：${sessionTitle(session)}`"
          @click="$emit('switch-session', session.id)"
          @keydown.enter="$emit('switch-session', session.id)"
          @keydown.space.prevent="$emit('switch-session', session.id)"
        >
          <div class="session-info">
            <span class="session-mode" :title="sessionTitle(session)">{{ sessionTitle(session) }}</span>
            <span class="session-meta">{{ session.filesCount }} 文件</span>
          </div>
          <div class="session-time">{{ formatTime(session.timestamp) }}</div>
          <button class="session-delete" title="永久删除项目" aria-label="永久删除项目" @click.stop="$emit('delete-session', session.id)" @keydown.stop>
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="12" height="12"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>
          </button>
        </div>
        <div v-if="sessions.length === 0" class="session-empty">暂无会话</div>
      </div>
    </div>

    <!-- 项目文件 -->
    <div v-if="hasFiles" class="sidebar-section sidebar-files">
      <div class="section-header">
        <span class="section-title">项目文件</span>
        <span class="file-count">{{ fileCount }}</span>
      </div>
      <div class="file-filter">
        <input
          :value="searchQuery"
          type="text"
          placeholder="搜索文件..."
          class="file-search"
          @input="$emit('update:searchQuery', $event.target.value)"
        />
      </div>
      <div class="file-tree">
        <div
          v-for="item in flatTreeItems"
          :key="item.id"
          class="tree-item"
          :class="{ selected: selectedPath === item.path, 'is-category': item.isCategory }"
        >
          <button
            v-if="item.isCategory"
            class="category-header"
            type="button"
            :aria-expanded="item.expanded"
            @click="$emit('toggle-category', item.categoryName)"
          >
            <span class="category-icon" aria-hidden="true">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
                <path d="M4 5a2 2 0 0 1 2-2h5l2 3h5a2 2 0 0 1 2 2v11a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V5z" />
              </svg>
            </span>
            <span class="category-name">{{ item.name }}</span>
            <span class="category-count">({{ item.count }})</span>
            <span class="expand-icon">{{ item.expanded ? '▼' : '▶' }}</span>
          </button>
          <button
            v-else
            v-show="item.visible"
            class="file-item"
            type="button"
            :aria-pressed="selectedPath === item.path"
            @click="$emit('select-file', { path: item.path })"
          >
            <span class="file-icon" aria-hidden="true">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
                <path d="M14 3H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V9z" />
                <path d="M14 3v6h6" />
              </svg>
            </span>
            <span class="file-name">{{ getFileName(item.path) }}</span>
          </button>
        </div>
      </div>
    </div>

    <div class="sidebar-section skills-section">
      <div class="section-header">
        <span class="section-title">可用 Skills/技能</span>
        <span class="file-count">{{ userSkills.length + workspaceSkills.length }}</span>
      </div>
      <div v-if="userSkills.length === 0 && workspaceSkills.length === 0" class="session-empty">
        暂无可用 Skills/技能。可在能力中心上传自定义技能。
      </div>
      <div v-for="skill in visibleSkills" :key="`${skill.source}-${skill.name}`" class="skill-item">
        <span class="skill-name">{{ skill.name }}</span>
        <span class="skill-source">{{ skill.source }}</span>
      </div>
      <button
        v-if="allSkills.length > SKILL_PREVIEW_LIMIT"
        type="button"
        class="skills-toggle"
        :aria-expanded="showAllSkills"
        @click="showAllSkills = !showAllSkills"
      >
        {{ showAllSkills ? '收起' : `查看全部 (${allSkills.length})` }}
      </button>
    </div>
  </div>
</template>

<script setup>
import { computed, ref } from 'vue'

const props = defineProps({
  sessionId: { type: String, default: '' },
  sessions: { type: Array, default: () => [] },
  hasFiles: { type: Boolean, default: false },
  fileCount: { type: Number, default: 0 },
  categories: { type: Array, default: () => [] },
  searchQuery: { type: String, default: '' },
  selectedPath: { type: String, default: '' },
  userSkills: { type: Array, default: () => [] },
  workspaceSkills: { type: Array, default: () => [] }
})

defineEmits(['new-session', 'switch-session', 'delete-session', 'update:searchQuery', 'toggle-category', 'select-file'])

const SKILL_PREVIEW_LIMIT = 6
const showAllSkills = ref(false)

const allSkills = computed(() => [
  ...props.userSkills.map(skill => ({ name: skill.name, source: '个人' })),
  ...props.workspaceSkills.map(skill => ({ name: skill.name, source: '工作区' }))
])

const visibleSkills = computed(() =>
  showAllSkills.value ? allSkills.value : allSkills.value.slice(0, SKILL_PREVIEW_LIMIT)
)

const flatTreeItems = computed(() => {
  const items = []
  for (const category of props.categories) {
    const categoryFiles = category.files?.value ?? category.files ?? []
    items.push({
      id: `cat-${category.name}`,
      isCategory: true,
      categoryName: category.name,
      name: category.name,
      icon: category.icon,
      count: categoryFiles.length,
      expanded: category.expanded
    })
    if (category.expanded) {
      for (const file of categoryFiles) {
        items.push({
          id: `file-${file.path}`,
          isCategory: false,
          path: file.path,
          visible: true
        })
      }
    }
  }
  return items
})

function getModeLabel(mode) {
  if (mode === 'create') return '新建'
  if (mode === 'modify') return '修改'
  if (mode === 'history') return '历史'
  return '调试'
}

function sessionTitle(session) {
  const text = String(session?.prompt || session?.requirement || '').trim()
  if (!text) return getModeLabel(session?.mode)
  return text.length > 32 ? `${text.slice(0, 32)}...` : text
}

function formatTime(timestamp) {
  if (!timestamp) return ''
  const diff = Date.now() - timestamp
  if (diff < 60000) return '刚刚'
  if (diff < 3600000) return `${Math.floor(diff / 60000)} 分钟前`
  if (diff < 86400000) return `${Math.floor(diff / 3600000)} 小时前`
  return new Date(timestamp).toLocaleDateString()
}

function getFileName(filePath) {
  return filePath.split('/').pop()
}
</script>

<style scoped>
.agent-sidebar {
  display: flex;
  flex-direction: column;
  height: 100%;
  overflow: hidden;
}
.sidebar-section {
  display: flex;
  flex-direction: column;
  min-height: 0;
}
.sidebar-files {
  flex: 1;
  overflow: hidden;
}
.section-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 12px 16px;
  border-bottom: 1px solid var(--border-color);
}
.section-title {
  font-size: 13px;
  font-weight: 600;
  color: var(--text-primary);
}
.section-btn {
  display: flex;
  align-items: center;
  justify-content: center;
  width: var(--control-min-size);
  height: var(--control-min-size);
  border: none;
  background: transparent;
  color: var(--text-secondary);
  border-radius: var(--radius-control);
  cursor: pointer;
  transition: all 150ms;
}
.section-btn:hover { background: var(--surface-subtle); color: var(--accent-primary); }
.file-count {
  font-size: 12px;
  color: var(--content-muted);
  background: var(--surface-subtle);
  padding: 2px 6px;
  border-radius: var(--radius-control);
}
.skills-section { max-height: 180px; overflow-y: auto; border-top: 1px solid var(--border-color); }
.skill-item { display: flex; justify-content: space-between; gap: 8px; padding: 7px 16px; font-size: 12px; }
.skill-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: var(--text-primary); }
.skill-source { flex: 0 0 auto; color: var(--text-tertiary); }
.skills-toggle {
  display: block;
  width: calc(100% - 24px);
  margin: 4px 12px 8px;
  padding: 5px 8px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: transparent;
  color: var(--text-secondary);
  font-size: 12px;
  cursor: pointer;
}
.skills-toggle:hover { background: var(--surface-subtle); color: var(--text-primary); }

/* 会话列表 */
.session-list {
  overflow-y: auto;
  max-height: 200px;
}
.session-item {
  display: flex;
  align-items: center;
  padding: 10px 16px;
  cursor: pointer;
  transition: background 150ms;
  gap: 8px;
}
.session-item:hover { background: var(--surface-subtle); }
.session-item:focus-visible,
.category-header:focus-visible,
.file-item:focus-visible,
.section-btn:focus-visible,
.session-delete:focus-visible {
  outline: 2px solid var(--primary);
  outline-offset: -2px;
}
.session-item.active { background: color-mix(in srgb, var(--primary), transparent 90%); }
.session-info {
  flex: 1;
  min-width: 0;
}
.session-mode {
  display: block;
  font-size: 13px;
  font-weight: 500;
  color: var(--text-primary);
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}
.session-meta {
  font-size: 12px;
  color: var(--text-tertiary);
}
.session-time {
  font-size: 12px;
  color: var(--text-tertiary);
  white-space: nowrap;
}
.session-delete {
  display: flex;
  align-items: center;
  justify-content: center;
  width: var(--control-min-size);
  height: var(--control-min-size);
  border: none;
  background: transparent;
  color: var(--text-tertiary);
  border-radius: var(--radius-control);
  cursor: pointer;
  opacity: 0;
  transition: all 150ms;
}
.session-item:hover .session-delete { opacity: 1; }
.session-delete:hover { background: color-mix(in srgb, var(--danger), transparent 90%); color: var(--danger); }
.session-empty {
  padding: 16px;
  text-align: center;
  font-size: 12px;
  color: var(--text-tertiary);
}

/* 文件树 */
.file-filter {
  padding: 8px 12px;
  border-bottom: 1px solid var(--border-color);
}
.file-search {
  width: 100%;
  padding: 6px 8px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  font-size: 12px;
  background: var(--bg-primary);
  color: var(--text-primary);
  outline: none;
  transition: border-color 150ms;
}
.file-search:focus { border-color: var(--primary); }
.file-tree {
  flex: 1;
  overflow-y: auto;
  padding: 4px 0;
}
.tree-item {
  min-height: 28px;
  display: flex;
  align-items: center;
}
.tree-item.is-category { font-weight: 500; cursor: pointer; }
.category-header {
  display: flex;
  align-items: center;
  gap: 4px;
  padding: 4px 12px;
  width: 100%;
  font-size: 12px;
  color: var(--text-secondary);
  border: none;
  background: transparent;
  text-align: left;
  cursor: pointer;
}
.category-header:hover { background: var(--surface-subtle); }
.category-icon,
.file-icon {
  display: inline-flex;
  flex-shrink: 0;
  color: var(--text-tertiary);
}
.category-icon svg,
.file-icon svg {
  width: 14px;
  height: 14px;
}
.category-name { flex: 1; }
.category-count { font-size: 12px; color: var(--text-tertiary); }
.expand-icon { font-size: 12px; color: var(--text-tertiary); }
.file-item {
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 4px 12px 4px 24px;
  cursor: pointer;
  width: 100%;
  font-size: 12px;
  color: var(--text-secondary);
  transition: background 150ms;
  border: none;
  background: transparent;
  text-align: left;
}
.file-item:hover { background: var(--surface-subtle); }
.file-item.selected { background: color-mix(in srgb, var(--primary), transparent 90%); color: var(--primary); }
.file-name { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
</style>
