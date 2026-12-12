<template>
  <div class="settings-page">
    <h1 class="page-title">设置</h1>
    <div class="settings-tabs" role="tablist" aria-label="设置分类">
      <button id="settings-tab-providers" :class="['tab', { active: currentTab === 'providers' }]" role="tab" aria-controls="settings-panel" :aria-selected="currentTab === 'providers'" :tabindex="currentTab === 'providers' ? 0 : -1" @click="currentTab = 'providers'" @keydown="handleTabKey">
        <svg class="tab-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="10"/><line x1="2" y1="12" x2="22" y2="12"/><path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z"/></svg>
        自定义供应商
      </button>
      <button id="settings-tab-apikey" :class="['tab', { active: currentTab === 'apikey' }]" role="tab" aria-controls="settings-panel" :aria-selected="currentTab === 'apikey'" :tabindex="currentTab === 'apikey' ? 0 : -1" @click="currentTab = 'apikey'" @keydown="handleTabKey">
        <svg class="tab-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M21 2l-2 2m-7.61 7.61a5.5 5.5 0 1 1-7.778 7.778 5.5 5.5 0 0 1 7.777-7.777zm0 0L15.5 7.5m0 0l3 3L22 7l-3-3m-3.5 3.5L19 4"/></svg>
        API Key/接口密钥管理
      </button>
      <button id="settings-tab-agent" :class="['tab', { active: currentTab === 'agent' }]" role="tab" aria-controls="settings-panel" :aria-selected="currentTab === 'agent'" :tabindex="currentTab === 'agent' ? 0 : -1" @click="currentTab = 'agent'" @keydown="handleTabKey">
        <svg class="tab-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="11" width="18" height="10" rx="2"/><circle cx="12" cy="5" r="2"/><path d="M12 7v4"/><line x1="8" y1="16" x2="8" y2="16"/><line x1="16" y1="16" x2="16" y2="16"/></svg>
        Agent 模型配置
      </button>
      <button id="settings-tab-github" :class="['tab', { active: currentTab === 'github' }]" role="tab" aria-controls="settings-panel" :aria-selected="currentTab === 'github'" :tabindex="currentTab === 'github' ? 0 : -1" @click="currentTab = 'github'" @keydown="handleTabKey">
        <svg class="tab-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M9 19c-5 1.5-5-2.5-7-3m14 6v-3.87a3.37 3.37 0 0 0-.94-2.61c3.14-.35 6.44-1.54 6.44-7A5.44 5.44 0 0 0 20 4.77 5.07 5.07 0 0 0 19.91 1S18.73.65 16 2.48a13.38 13.38 0 0 0-7 0C6.27.65 5.09 1 5.09 1A5.07 5.07 0 0 0 5 4.77a5.44 5.44 0 0 0-1.5 3.78c0 5.42 3.3 6.61 6.44 7A3.37 3.37 0 0 0 9 18.13V22"/></svg>
        GitHub
      </button>
      <button v-if="isSuperUser" id="settings-tab-admin" :class="['tab', { active: currentTab === 'admin' }]" role="tab" aria-controls="settings-panel" :aria-selected="currentTab === 'admin'" :tabindex="currentTab === 'admin' ? 0 : -1" @click="currentTab = 'admin'" @keydown="handleTabKey">
        <svg class="tab-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M12 2L2 7l10 5 10-5-10-5z"/><path d="M2 17l10 5 10-5"/><path d="M2 12l10 5 10-5"/></svg>
        系统模型管理
      </button>
      <button v-if="isSuperUser" id="settings-tab-unified" :class="['tab', { active: currentTab === 'unified' }]" role="tab" aria-controls="settings-panel" :aria-selected="currentTab === 'unified'" :tabindex="currentTab === 'unified' ? 0 : -1" @click="currentTab = 'unified'" @keydown="handleTabKey">
        <svg class="tab-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="3" width="18" height="18" rx="2"/><line x1="9" y1="9" x2="15" y2="9"/><line x1="9" y1="13" x2="15" y2="13"/><line x1="9" y1="17" x2="12" y2="17"/></svg>
        统一模型配置
      </button>
    </div>
    <div id="settings-panel" class="settings-content" role="tabpanel" :aria-labelledby="`settings-tab-${currentTab}`" tabindex="0">
      <DynamicProviderManager v-if="currentTab === 'providers'" />
      <APIKeyManager v-else-if="currentTab === 'apikey'" />
      <AgentModelConfig v-else-if="currentTab === 'agent'" />
      <GithubConfigPanel v-else-if="currentTab === 'github'" />
      <AdminModelManager v-else-if="currentTab === 'admin' && isSuperUser" />
      <UnifiedModelConfig v-else-if="currentTab === 'unified' && isSuperUser" />
    </div>
  </div>
</template>

<script setup>
import { ref, computed, onMounted, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { useUserStore } from '@/stores/user'
import DynamicProviderManager from '@/components/settings/DynamicProviderManager.vue'
import APIKeyManager from '@/components/settings/APIKeyManager.vue'
import AgentModelConfig from '@/components/settings/AgentModelConfig.vue'
import AdminModelManager from '@/components/settings/AdminModelManager.vue'
import UnifiedModelConfig from '@/components/settings/UnifiedModelConfig.vue'
import GithubConfigPanel from '@/components/GithubConfigPanel.vue'

const route = useRoute()
const router = useRouter()
const userStore = useUserStore()
const isSuperUser = computed(() => userStore.isSuperUser)
const currentTab = ref('providers')
const SETTINGS_TAB_STORAGE_KEY = 'settings-active-tab'

function isTabAllowed(tab) {
  if (!tab) return false
  if (['admin', 'unified'].includes(tab)) return isSuperUser.value
  return ['providers', 'apikey', 'agent', 'github'].includes(tab)
}

function resolveInitialTab() {
  if (isTabAllowed(route.query.tab)) return route.query.tab
  try {
    const stored = sessionStorage.getItem(SETTINGS_TAB_STORAGE_KEY)
    if (isTabAllowed(stored)) return stored
  } catch {
    // 忽略禁用存储的情况
  }
  return 'providers'
}

// tab 状态写回 URL：整页重载后仍能停留在用户选择的 tab。
watch(currentTab, tab => {
  try {
    sessionStorage.setItem(SETTINGS_TAB_STORAGE_KEY, tab)
  } catch {
    // 忽略禁用存储的情况
  }
  if (route.query.tab === tab) return
  const query = { ...route.query, tab }
  router.replace({ query })
})

function handleTabKey(event) {
  const tabs = [...event.currentTarget.parentElement.querySelectorAll('[role="tab"]')]
  const index = tabs.indexOf(event.currentTarget)
  let next = index
  if (event.key === 'ArrowRight' || event.key === 'ArrowDown') next = (index + 1) % tabs.length
  if (event.key === 'ArrowLeft' || event.key === 'ArrowUp') next = (index - 1 + tabs.length) % tabs.length
  if (event.key === 'Home') next = 0
  if (event.key === 'End') next = tabs.length - 1
  if (next === index) return
  event.preventDefault()
  tabs[next].click()
  tabs[next].focus()
}

onMounted(() => {
  currentTab.value = resolveInitialTab()
})
</script>

<style scoped>
.settings-page {
  flex: 1;
  min-height: 0;
  width: 100%;
  max-width: 1200px;
  margin: 0 auto;
  padding: 32px;
  overflow-x: hidden;
  overflow-y: auto;
  -webkit-overflow-scrolling: touch;
  overscroll-behavior: contain;
  box-sizing: border-box;
  color: var(--text-primary);
}
.page-title { font-size: 24px; margin-bottom: 24px; color: var(--text-primary); }
.settings-tabs-wrap { position: relative; margin-bottom: 24px; }
.settings-tabs { display: flex; gap: 8px; border-bottom: 1px solid var(--border-color); overflow-x: auto; scrollbar-width: thin; }
.tabs-scroll-hint { display: none; }
.tab { flex: 0 0 auto; padding: 13px 18px; background: transparent; border: none; border-bottom: 3px solid transparent; cursor: pointer; font-size: 15px; color: var(--text-secondary); transition: all 150ms; display: flex; align-items: center; gap: 8px; }
.tab:hover { color: #409eff; }
.tab.active { color: #409eff; border-bottom-color: #409eff; font-weight: 600; }
.tab-icon { width: 18px; height: 18px; }
.settings-content { min-width: 0; background: var(--bg-primary); border-radius: var(--radius-card); box-shadow: var(--shadow-sm); }
.tab:focus-visible, .settings-content:focus-visible { outline: 2px solid var(--focus-ring-color); outline-offset: 2px; }
@media (max-width: 600px) {
  .settings-page { padding: 20px 16px; }
  .page-title { font-size: 22px; margin-bottom: 18px; }
  .settings-tabs { margin-right: -16px; padding-right: 16px; }
  .tab { padding: 12px 14px; font-size: 14px; }
}
</style>
