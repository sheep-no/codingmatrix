<template>
  <Teleport to="body">
    <div v-if="modelValue" class="modal-overlay" @click.self="$emit('update:modelValue', false)">
      <div class="modal-content version-modal"><div class="modal-header"><h3>版本历史</h3><button class="modal-close" @click="$emit('update:modelValue', false)"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18" /><line x1="6" y1="6" x2="18" y2="18" /></svg></button></div>
        <div class="modal-body">
          <div v-for="(version, i) in localVersions" :key="'local-'+i" class="version-item">
            <div class="version-header"><span class="version-label">{{ version.label || '本地版本' }}</span><span class="version-time">{{ new Date(version.timestamp).toLocaleString('zh-CN') }}</span></div>
            <pre class="version-code">{{ version.source === 'generated' ? '生成时的初始版本' : '本地保存的文件版本' }}</pre>
            <div class="version-actions">
              <button class="btn btn-sm btn-outline" @click="$emit('restore', i)">恢复此版本</button>
              <button class="btn btn-sm btn-outline" @click="$emit('viewDiff', i)">查看差异</button>
            </div>
          </div>
          <div v-for="(snap, i) in snapshots" :key="'s'+i" class="version-item">
            <div class="version-header"><span class="version-label">{{ snap.tag || '快照' }}</span><span class="version-time">{{ new Date(snap.timestamp).toLocaleString('zh-CN') }}</span></div>
            <pre class="version-code">{{ snap.message || '快照记录' }}</pre>
            <div class="version-actions"><button class="btn btn-sm btn-outline" :disabled="!snap.tag" @click="$emit('rollback', snap.tag)">回滚到此快照</button></div>
          </div>
          <div v-if="!hasEntries" class="empty-versions"><p>暂无版本记录和快照</p></div>
        </div>
      </div>
    </div>
  </Teleport>
</template>

<script setup>
import { computed } from 'vue'

const props = defineProps({
  modelValue: Boolean,
  snapshots: { type: Array, default: () => [] },
  file: { type: Object, default: null },
  fileVersions: { type: Object, default: () => ({}) }
})
defineEmits(['update:modelValue', 'rollback', 'restore', 'viewDiff'])

const localVersions = computed(() => {
  const path = props.file?.path
  const versions = path ? props.fileVersions?.[path] : null
  return Array.isArray(versions) ? versions : []
})

const hasEntries = computed(() => localVersions.value.length > 0 || (props.snapshots?.length || 0) > 0)
</script>
