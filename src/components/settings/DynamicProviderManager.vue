<template>
  <div class="dynamic-provider-manager">
    <h2 class="section-title">自定义供应商管理</h2>
    <p class="section-desc">通过接口地址和协议类型添加任意支持的供应商，系统自动拉取模型列表</p>

    <div v-if="loadError" class="load-error" role="alert">
      <span>{{ loadError }}</span>
      <button class="action-btn" type="button" @click="loadProviders">重新加载</button>
    </div>
    
    <!-- 添加供应商表单 -->
    <div class="add-provider-form">
      <h3 class="form-title">添加供应商</h3>
      <div class="form-grid">
        <div class="form-group">
          <label for="provider-name">供应商名称</label>
          <input
            id="provider-name"
            v-model="form.name"
            type="text"
            placeholder="例如：公司内网网关"
            class="form-input"
            :aria-invalid="Boolean(nameError)"
            :aria-describedby="nameError ? 'provider-name-error' : undefined"
          />
          <p v-if="nameError" id="provider-name-error" class="field-error" role="alert">{{ nameError }}</p>
        </div>
        <div class="form-group">
          <label for="provider-base_url">接口地址</label>
          <input
            id="provider-base_url"
            v-model="form.base_url"
            type="text"
            placeholder="https://api.example.com/v1"
            class="form-input"
            :aria-invalid="Boolean(baseUrlError)"
            :aria-describedby="baseUrlError ? 'provider-base_url-error' : undefined"
          />
          <p v-if="baseUrlError" id="provider-base_url-error" class="field-error" role="alert">{{ baseUrlError }}</p>
        </div>
        <div class="form-group">
          <label for="provider-protocol">协议类型</label>
          <select id="provider-protocol" v-model="form.protocol" class="form-select">
            <option value="openai">OpenAI 兼容</option>
            <option value="anthropic">Anthropic 原生</option>
          </select>
        </div>
        <div class="form-group">
          <label for="provider-api_key">API Key/接口密钥</label>
          <input id="provider-api_key" v-model="form.api_key" type="password" placeholder="输入 API Key/接口密钥" class="form-input" />
        </div>
      </div>
      <button
        :disabled="submitting || !form.name || !form.base_url || !form.api_key || Boolean(baseUrlError) || Boolean(nameError)"
        class="submit-btn"
        @click="submitForm"
      >
        {{ submitting ? '添加中...' : '添加供应商' }}
      </button>
    </div>

    <!-- 供应商列表 -->
    <div v-if="providers.length > 0" class="provider-list">
      <h3 class="list-title">已添加的供应商（{{ providers.length }}）</h3>
      
      <div v-for="p in providers" :key="p.id" class="provider-card">
        <div class="provider-header">
          <div class="provider-info">
            <span class="provider-name">{{ p.name }}</span>
            <span class="provider-url">{{ p.base_url }}</span>
          </div>
          <div class="provider-meta">
            <span :class="['protocol-badge', p.protocol]">{{ p.protocol === 'anthropic' ? 'Anthropic 原生' : 'OpenAI 兼容' }}</span>
            <span :class="['status-badge', p.enabled ? 'enabled' : 'disabled']">
              {{ p.enabled ? '已启用' : '已禁用' }}
            </span>
          </div>
        </div>

        <!-- 模型列表 -->
        <div class="models-section">
          <div class="models-header">
            <span class="models-title">模型列表（{{ (p.models || []).length }}）</span>
            <div class="models-actions">
              <button class="btn-sm sync-btn" :disabled="isBusy(p.id, 'sync')" @click="syncModelsAction(p.id)">
                {{ isBusy(p.id, 'sync') ? '同步中...' : '同步模型' }}
              </button>
              <button class="btn-sm test-btn" :disabled="isBusy(p.id, 'test')" @click="testProviderAction(p.id)">
                {{ isBusy(p.id, 'test') ? '测试中...' : '测试连接' }}
              </button>
            </div>
          </div>
          
          <div v-if="p.sync_error" class="sync-error">
            {{ p.sync_error }}
          </div>
          
          <div v-if="p.last_sync > 0" class="sync-info">
            最后同步：{{ formatTime(p.last_sync) }}
          </div>

          <div v-if="(p.models || []).length > 0" class="model-tags">
            <span v-for="m in (p.models || []).slice(0, 20)" :key="m.id || m" class="model-tag">
              {{ typeof m === 'string' ? m : m.id }}
            </span>
            <span v-if="(p.models || []).length > 20" class="more-tag">
              +{{ (p.models || []).length - 20 }}
            </span>
          </div>
          <div v-else class="empty-models">
            点击"同步模型"拉取模型列表
          </div>
        </div>

        <!-- 操作按钮 -->
        <div class="provider-actions">
          <button
            class="action-btn toggle-btn"
            :disabled="isBusy(p.id, 'toggle')"
            @click="toggleProviderAction(p.id)"
          >
            {{ isBusy(p.id, 'toggle') ? '处理中...' : (p.enabled ? '禁用' : '启用') }}
          </button>
          <button
            class="action-btn delete-btn"
            :disabled="isBusy(p.id, 'delete')"
            @click="deleteProviderAction(p.id)"
          >
            {{ isBusy(p.id, 'delete') ? '删除中...' : '删除' }}
          </button>
        </div>
      </div>
    </div>

    <div v-else class="empty-state">
      <p>暂无自定义供应商</p>
    </div>
  </div>
</template>

<script setup>
import { ref, reactive, computed, onMounted } from 'vue'
import { useProviderStore } from '@/stores/providers'
import { ElMessage, ElMessageBox } from 'element-plus'
import { useApiKeyStore } from '@/stores/apikey'

const store = useProviderStore()
const apiKeyStore = useApiKeyStore()
const submitting = ref(false)
const loadError = ref('')
const providers = computed(() => store.providers)

// Per-provider loading tracking: Set of "providerId:action" strings
const busyActions = ref(new Set())

function isBusy(providerId, action) {
  return busyActions.value.has(`${providerId}:${action}`)
}

function setBusy(providerId, action, busy) {
  const key = `${providerId}:${action}`
  if (busy) {
    busyActions.value.add(key)
  } else {
    busyActions.value.delete(key)
  }
}

const form = reactive({
  name: '',
  base_url: '',
  protocol: 'openai',
  api_key: '',
})

function validateBaseUrl(value) {
  if (!value) return ''
  let parsed
  try {
    parsed = new URL(value)
  } catch {
    return '请输入完整的 http/https 接口地址，例如 https://api.example.com/v1'
  }
  if (!['http:', 'https:'].includes(parsed.protocol)) {
    return '接口地址必须使用 http 或 https 协议'
  }
  if (!parsed.hostname) {
    return '接口地址缺少主机名'
  }
  return ''
}

const baseUrlError = computed(() => validateBaseUrl(form.base_url.trim()))
const nameError = computed(() => {
  const name = form.name.trim().toLowerCase()
  if (!name) return ''
  const exists = providers.value.some(provider => String(provider.name || '').trim().toLowerCase() === name)
  return exists ? '名称已存在，请换一个名称' : ''
})

async function loadProviders() {
  loadError.value = ''
  store.loadFromStorage()
  try {
    await store.listProviders()
  } catch (e) {
    loadError.value = e.message || '供应商列表加载失败，请重试'
  }
}

onMounted(loadProviders)

async function submitForm() {
  if (!form.name || !form.base_url || !form.api_key) {
    ElMessage.warning('请填写所有必填字段')
    return
  }
  if (baseUrlError.value) {
    ElMessage.warning(baseUrlError.value)
    return
  }
  if (nameError.value) {
    ElMessage.warning(nameError.value)
    return
  }
  submitting.value = true
  try {
    const publicKey = await apiKeyStore.fetchPublicKey()
    const { encryptWithRSAPublicKey } = await import('@/utils/crypto')
    const protocol = form.protocol
    const added = await store.addProvider({
      name: form.name,
      base_url: form.base_url.trim(),
      protocol,
      encrypted_api_key: await encryptWithRSAPublicKey(form.api_key, publicKey),
    })
    const providerName = form.name
    form.name = ''
    form.base_url = ''
    form.api_key = ''
    form.protocol = 'openai'
    // 添加后立即拉取模型：既验证接口连通与密钥有效性，也让供应商可被模型路由使用
    const syncResult = added?.id ? await syncAfterAdd(added.id, protocol) : null
    if (syncResult?.ok) {
      ElMessage.success(`供应商 "${providerName}" 已添加，同步到 ${syncResult.count} 个模型`)
    } else {
      ElMessage.warning(
        `供应商 "${providerName}" 已添加，但模型同步失败：${syncResult?.error || '未知错误'}。可稍后点击「同步模型」重试`
      )
    }
  } catch (e) {
    ElMessage.error('添加失败：' + (e.message || '未知错误'))
  } finally {
    submitting.value = false
  }
}

async function syncAfterAdd(id, protocol) {
  try {
    const result = await store.syncModels(id, true)
    if (result?.error) return { ok: false, error: result.error }
    // Anthropic 的模型列表是本地常量，需再测一次连接才能确认密钥可用
    if (protocol === 'anthropic') {
      const test = await store.testProvider(id)
      if (!test?.success) return { ok: false, error: test?.message || '连接测试失败' }
    }
    return { ok: true, count: result?.count ?? 0 }
  } catch (e) {
    return { ok: false, error: e.message || '未知错误' }
  }
}

async function deleteProviderAction(id) {
  const p = store.providers.find(x => x.id === id)
  try {
    await ElMessageBox.confirm(`确定要删除供应商 "${p?.name}" 吗？`, '确认删除', {
      type: 'warning',
      confirmButtonText: '确定',
      cancelButtonText: '取消',
    })
  } catch {
    return
  }
  setBusy(id, 'delete', true)
  try {
    await store.deleteProvider(id)
    ElMessage.success('供应商已删除')
  } catch (e) {
    ElMessage.error('删除失败：' + (e.message || '未知错误'))
  } finally {
    setBusy(id, 'delete', false)
  }
}

async function toggleProviderAction(id) {
  setBusy(id, 'toggle', true)
  try {
    await store.toggleProvider(id)
    const p = store.providers.find(x => x.id === id)
    ElMessage.success(`供应商已${p?.enabled ? '启用' : '禁用'}`)
  } catch (e) {
    ElMessage.error('操作失败：' + (e.message || '未知错误'))
  } finally {
    setBusy(id, 'toggle', false)
  }
}

async function syncModelsAction(id) {
  setBusy(id, 'sync', true)
  try {
    const result = await store.syncModels(id, true)
    if (result.error) {
      ElMessage.warning('同步失败：' + result.error)
    } else {
      ElMessage.success(`同步完成，共 ${result.count} 个模型`)
    }
  } catch (e) {
    ElMessage.error('同步失败：' + (e.message || '未知错误'))
  } finally {
    setBusy(id, 'sync', false)
  }
}

async function testProviderAction(id) {
  setBusy(id, 'test', true)
  try {
    const result = await store.testProvider(id)
    if (result.success) {
      ElMessage.success('连接测试成功：' + result.message)
    } else {
      ElMessage.warning('连接测试失败：' + result.message)
    }
  } catch (e) {
    ElMessage.error('测试失败：' + (e.message || '未知错误'))
  } finally {
    setBusy(id, 'test', false)
  }
}

function formatTime(ts) {
  if (!ts) return '从未'
  const d = new Date(ts * 1000)
  const now = new Date()
  const diff = Math.floor((now - d) / 1000)
  if (diff < 60) return '刚刚'
  if (diff < 3600) return `${Math.floor(diff / 60)} 分钟前`
  if (diff < 86400) return `${Math.floor(diff / 3600)} 小时前`
  return `${Math.floor(diff / 86400)} 天前`
}
</script>

<style scoped>
.dynamic-provider-manager {
  padding: 20px;
  max-width: 1000px;
  margin: 0 auto;
}

.section-title {
  font-size: 20px;
  font-weight: 600;
  margin-bottom: 8px;
  color: var(--text-primary);
}

.section-desc {
  font-size: 14px;
  color: var(--text-tertiary);
  margin-bottom: 24px;
}

.add-provider-form {
  background: var(--bg-secondary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  padding: 20px;
  margin-bottom: 24px;
}

.form-title {
  font-size: 16px;
  font-weight: 600;
  margin-bottom: 16px;
  color: var(--text-primary);
}

.form-grid {
  display: grid;
  grid-template-columns: repeat(2, 1fr);
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 16px;
  margin-bottom: 16px;
}

.form-group label {
  display: block;
  font-size: 13px;
  color: var(--text-secondary);
  margin-bottom: 4px;
}

.form-input,
.form-select {
  padding: 8px 12px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  font-size: 14px;
  color: var(--text-primary);
  background: var(--bg-primary);
  width: 100%;
}

.form-input:focus,
.form-select:focus {
  border-color: var(--primary);
  outline: none;
}

.field-error {
  margin: 4px 0 0;
  font-size: 12px;
  color: var(--danger, #ef4444);
}

.submit-btn {
  padding: 10px 24px;
  background: var(--primary);
  color: var(--bg-primary);
  border: none;
  border-radius: var(--radius-control);
  font-size: 14px;
  font-weight: 500;
  cursor: pointer;
}

.submit-btn:hover:not(:disabled) {
  background: var(--primary-hover);
}

.submit-btn:disabled {
  opacity: 0.6;
  cursor: not-allowed;
}

.list-title {
  font-size: 16px;
  font-weight: 600;
  margin-bottom: 16px;
  color: var(--text-primary);
}

.provider-list {
  display: flex;
  flex-direction: column;
  gap: 16px;
}

.provider-card {
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  padding: 20px;
  background: var(--bg-primary);
}

.provider-header {
  display: flex;
  justify-content: space-between;
  align-items: flex-start;
  margin-bottom: 16px;
}

.provider-name {
  font-size: 16px;
  font-weight: 600;
  display: block;
  color: var(--text-primary);
}

.provider-url {
  font-size: 13px;
  color: var(--text-tertiary);
  display: block;
  margin-top: 4px;
  overflow-wrap: anywhere;
}

.provider-meta {
  display: flex;
  gap: 8px;
  align-items: center;
}

.protocol-badge {
  padding: 2px 8px;
  border-radius: var(--radius-control);
  font-size: 12px;
  font-weight: 500;
}

.protocol-badge.openai {
  background: var(--success-bg);
  color: var(--success);
}

.protocol-badge.anthropic {
  background: var(--primary-50);
  color: var(--color-primary-700);
}

.status-badge {
  padding: 2px 8px;
  border-radius: var(--radius-control);
  font-size: 12px;
}

.status-badge.enabled {
  background: var(--success-bg);
  color: var(--success);
}

.status-badge.disabled {
  background: var(--bg-tertiary);
  color: var(--text-tertiary);
}

.models-section {
  background: var(--bg-secondary);
  border-radius: var(--radius-control);
  padding: 16px;
  margin-bottom: 16px;
}

.models-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  margin-bottom: 12px;
}

.models-title {
  font-size: 14px;
  font-weight: 500;
  color: var(--text-primary);
}

.models-actions {
  display: flex;
  gap: 8px;
}

.btn-sm {
  padding: 4px 12px;
  font-size: 13px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  cursor: pointer;
  background: var(--bg-primary);
  transition: all 150ms;
}

.btn-sm:disabled {
  opacity: 0.5;
  cursor: not-allowed;
}

.sync-btn {
  color: var(--primary);
  border-color: var(--primary-200);
}

.sync-btn:hover:not(:disabled) {
  background: var(--primary-50);
}

.test-btn {
  color: var(--success);
  border-color: var(--success-bg);
}

.test-btn:hover:not(:disabled) {
  background: var(--success-bg);
}

.sync-btn:hover:not(:disabled) {
  background: var(--primary-50);
}

.test-btn {
  color: var(--success);
  border-color: var(--success-bg);
}

.test-btn:hover:not(:disabled) {
  background: var(--success-bg);
}

.sync-error {
  padding: 8px 12px;
  background: var(--danger-bg);
  border: 1px solid var(--danger-100);
  border-radius: var(--radius-control);
  color: var(--danger);
  font-size: 13px;
  margin-bottom: 8px;
}
.load-error {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  margin-bottom: 16px;
  padding: 12px 14px;
  border: 1px solid #f3b7b7;
  border-radius: var(--radius-control);
  background: #fff5f5;
  color: #b42318;
}
@media (max-width: 600px) {
  .load-error { align-items: flex-start; flex-direction: column; }
  .form-grid { grid-template-columns: minmax(0, 1fr); }
  .provider-header { flex-direction: column; gap: 8px; }
  .models-header { flex-direction: column; align-items: stretch; gap: 8px; }
}

.sync-info {
  font-size: 12px;
  color: var(--text-tertiary);
  margin-bottom: 8px;
}

.model-tags {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
}

.model-tag {
  padding: 4px 10px;
  background: var(--bg-primary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  font-size: 12px;
  color: var(--text-secondary);
}

.more-tag {
  padding: 4px 10px;
  background: var(--primary-50);
  border-radius: var(--radius-control);
  font-size: 12px;
  color: var(--primary);
}

.empty-models {
  text-align: center;
  color: var(--text-tertiary);
  font-size: 13px;
  padding: 16px;
}

.provider-actions {
  display: flex;
  gap: 8px;
}

.action-btn {
  padding: 6px 16px;
  border: none;
  border-radius: var(--radius-control);
  cursor: pointer;
  font-size: 14px;
}

.action-btn:disabled {
  opacity: 0.6;
  cursor: not-allowed;
}

.toggle-btn {
  background: var(--primary-50);
  color: var(--primary);
}

.toggle-btn:hover:not(:disabled) {
  background: var(--primary-100);
}

.delete-btn {
  background: var(--danger-bg);
  color: var(--danger);
}

.delete-btn:hover:not(:disabled) {
  background: var(--danger-100);
}

.empty-state {
  text-align: center;
  padding: 60px 20px;
  color: var(--text-tertiary);
  background: var(--bg-secondary);
  border-radius: var(--radius-control);
}
</style>
