<template>
  <main class="capability-page">
    <header class="page-header">
      <button class="back" type="button" @click="$router.push('/')">返回</button>
      <div>
        <h1>能力中心</h1>
        <p>视觉、知识库、沙箱、Skills/技能 与 Agent Host/主机会话都在这里。</p>
      </div>
    </header>

    <div class="capability-layout">
    <nav class="tabs" role="tablist" aria-label="能力中心导航" aria-orientation="vertical">
      <button
        v-for="tab in tabs"
        :key="tab.id"
        :id="`tab-${tab.id}`"
        type="button"
        :class="{ active: activeTab === tab.id }"
        :aria-selected="activeTab === tab.id"
        role="tab"
        aria-controls="capability-panel"
        :tabindex="activeTab === tab.id ? 0 : -1"
        @click="activeTab = tab.id"
        @keydown="navigateTabs($event, tab.id)"
      ><span>{{ tab.label }}</span><small>{{ tab.description }}</small></button>
    </nav>

    <div id="capability-panel" class="panel-content" role="tabpanel" :aria-labelledby="`tab-${activeTab}`" tabindex="0">
    <section v-if="activeTab === 'vision'" class="panel">
      <h2>视觉工具</h2>
      <p class="panel-description">上传一张图片，选择分析、OCR/文字识别或代码生成。</p>
       <label class="drop-zone" @dragover.prevent @drop.prevent="dropVisionFile">
         <strong>{{ visionFile ? visionFile.name : '拖入图片，或点击选择文件' }}</strong>
         <span>{{ visionFile ? '已选择图片，点击可更换' : '选择设备中的图片，开始处理' }}</span>
         <input type="file" accept="image/*" @change="setVisionFile" />
       </label>
      <label class="field-label" for="vision-prompt">处理要求</label>
      <textarea id="vision-prompt" v-model="visionPrompt" placeholder="例如：描述图片中的布局、文字和颜色"></textarea>
       <LoadingState v-if="panelStates.vision.loading" label="正在处理图片..." />
       <ErrorState v-else-if="panelStates.vision.error" :message="panelStates.vision.error" @retry="runVision(lastVisionOperation)" />
       <p v-if="!visionFile" class="hint">请先选择一张图片，下面的操作按钮才会启用。</p>
       <div class="actions">
        <button type="button" class="primary" :disabled="!visionFile || panelStates.vision.loading" @click="runVision('analyze')">分析图片</button>
        <button type="button" :disabled="!visionFile || panelStates.vision.loading" @click="runVision('ocr')">OCR/文字识别</button>
        <button type="button" :disabled="!visionFile || panelStates.vision.loading" @click="runVision('code')">截图转代码</button>
        <button type="button" :disabled="!visionFile || panelStates.vision.loading" @click="runVision('safety')">安全检查</button>
      </div>
       <pre v-if="result && !panelStates.vision.error">{{ result }}</pre>
    </section>

      <section v-else-if="activeTab === 'skills'" class="panel">
      <div class="panel-title"><h2>Skills/技能</h2><button type="button" @click="loadSkills(true)">刷新</button></div>
      <div class="form-grid">
        <label class="field-label">名称<input v-model="skill.name" placeholder="字母或汉字开头，可含数字、下划线、连字符" /></label>
        <label class="field-label">分类
          <select v-model="skill.category" aria-label="Skill/技能分类">
            <option value="workflow">工作流</option>
            <option value="tool">工具</option>
            <option value="api">API 层</option>
            <option value="reviewer">审查</option>
            <option value="validation">验证与修复</option>
            <option value="orchestrator">编排</option>
            <option value="other">其他</option>
          </select>
        </label>
        <label class="field-label full-width">描述<input v-model="skill.description" placeholder="说明它的用途" /></label>
        <label class="field-label full-width">说明内容<textarea v-model="skill.content" placeholder="编写技能说明和执行步骤"></textarea></label>
      </div>
      <button type="button" class="primary" :disabled="busy || !skill.name.trim() || !skill.content.trim() || !skillNameValid" @click="saveSkill">上传 Skill/技能</button>
       <p v-if="!skill.name.trim() || !skill.content.trim()" class="hint">填写「名称」和「说明内容」后即可上传 Skill/技能。</p>
       <p v-else-if="!skillNameValid" class="hint" role="alert">名称需以字母或汉字开头，可含字母、数字、汉字、下划线、连字符，长度 1-64。</p>
       <p v-if="skillsActionError" class="action-error" role="alert">{{ skillsActionError }}</p>
       <LoadingState v-if="panelStates.skills.loading" label="正在加载 Skills/技能..." />
       <ErrorState v-else-if="panelStates.skills.error" :message="panelStates.skills.error" @retry="loadSkills(true)" />
       <div v-for="item in skills" :key="item.name" class="list-row">
         <span>{{ item.name }} · {{ item.source === 'workspace' ? '内置' : item.category }}</span>
         <button v-if="item.source !== 'workspace'" type="button" @click="removeSkill(item.name)">删除</button>
       </div>
       <div v-if="!panelStates.skills.loading && !panelStates.skills.error && skills.length === 0" class="empty">
         暂无自定义 Skills/技能。可上传一个，或使用 Agent 工作台内置技能。
       </div>
    </section>

    <section v-else-if="activeTab === 'host'" class="panel">
      <div class="panel-title"><h2>Agent Host/主机会话</h2><button type="button" @click="loadHosts(true)">刷新</button></div>
       <LoadingState v-if="panelStates.host.loading" label="正在加载 Agent Host/主机会话..." />
       <ErrorState v-else-if="panelStates.host.error" :message="panelStates.host.error" @retry="loadHosts(true)" />
       <div v-else-if="hosts.length === 0" class="empty">
         暂无在线 Agent Host/主机会话。用 VS Code 扩展连接后，主机会话会出现在这里。
       </div>
      <div v-for="host in hosts" :key="host.session_id" class="list-row column">
        <strong>{{ host.workspace_id }}</strong>
        <span>{{ host.session_id }} · {{ hostStatusLabel(host.control_status) }}</span>
        <div class="actions">
          <button type="button" @click="controlHost(host.session_id, 'pause')">暂停</button>
          <button type="button" @click="controlHost(host.session_id, 'resume')">恢复</button>
          <button type="button" @click="controlHost(host.session_id, 'cancel')">取消</button>
          <button type="button" @click="readActions(host.session_id)">查看待执行动作</button>
        </div>
      </div>
      <p v-if="hostActionError" class="action-error" role="alert">{{ hostActionError }}</p>
      <pre v-if="hostActions">{{ hostActions }}</pre>
    </section>

    <section v-else-if="activeTab === 'knowledge'" class="panel">
      <div class="panel-title">
        <h2>知识库</h2>
        <div class="actions">
          <button v-if="failedKnowledgeDocs.length" type="button" @click="clearFailedKnowledgeDocs">清理失败文档</button>
          <button type="button" @click="loadKnowledgeDocs(true)">刷新</button>
        </div>
      </div>
      <div v-if="permissionDenied" class="permission-notice" role="status">
        <strong>需要管理员权限</strong>
        <p>{{ permissionMessage() }}</p>
      </div>
      <template v-else>
      <label class="drop-zone" @dragover.prevent @drop.prevent="dropKnowledgeFile">
        <span>拖入文档，或点击选择文件</span>
        <input type="file" accept=".txt,.md,.pdf,.docx,.py,.js,.ts,.json,.yaml,.yml,.csv,.log" @change="uploadKnowledge" />
      </label>
      <form class="search-form" @submit.prevent="searchKnowledge">
        <input
          v-model="knowledgeQuery"
          aria-label="搜索知识库内容"
          aria-describedby="knowledge-search-tip"
          placeholder="用一句话描述要查的内容，例如：图表编辑器支持 CSV 上传"
          :disabled="knowledgeSearching"
        />
        <button type="submit" :disabled="knowledgeSearching">{{ knowledgeSearching ? '检索中...' : '搜索' }}</button>
      </form>
      <p id="knowledge-search-tip" class="hint">知识库按语义相似度检索，建议用一句话描述要查的内容；单个短词可能匹配不到。</p>
      <p v-if="knowledgeSearching" class="hint" role="status">正在检索知识库...</p>
      <p v-if="knowledgeActionError" class="action-error" role="alert">{{ knowledgeActionError }}</p>
      <div v-if="knowledgeSearchResults.length" class="search-results">
        <h3>搜索结果</h3>
        <div v-for="item in knowledgeSearchResults" :key="item.id || item.chunk_id" class="result-row">
          {{ item.content || item.text || item.filename }}
        </div>
      </div>
      <p v-else-if="knowledgeSearched" class="hint" role="status">
        未找到相关内容。知识库按语义相似度检索，建议换一句更完整的描述再试。
      </p>
       <LoadingState v-if="panelStates.knowledge.loading" label="正在加载知识库..." />
       <ErrorState v-else-if="panelStates.knowledge.error" :message="panelStates.knowledge.error" @retry="loadKnowledgeDocs(true)" />
      <div v-for="doc in knowledgeDocs" :key="doc.id" class="list-row">
        <span>
          {{ doc.filename }} · {{ doc.chunk_count || 0 }} 个片段
          <span v-if="doc.status === 'failed'" class="doc-badge">处理失败</span>
          <small v-if="doc.status === 'failed'" class="doc-error">{{ doc.error_message || '处理失败' }}</small>
        </span>
        <div class="actions">
          <button v-if="doc.status === 'failed'" type="button" @click="retryKnowledgeDoc(doc)">重试</button>
          <button type="button" @click="removeKnowledgeDoc(doc.id)">删除</button>
        </div>
      </div>
       <div v-if="!panelStates.knowledge.loading && !panelStates.knowledge.error && knowledgeDocs.length === 0" class="empty">暂无知识库文档</div>
      </template>
    </section>

    <section v-else-if="activeTab === 'sandbox'" class="panel">
      <div class="panel-title"><h2>代码执行沙箱</h2></div>
      <div v-if="permissionDenied" class="permission-notice" role="status">
        <strong>需要管理员权限</strong>
        <p>{{ permissionMessage() }}</p>
      </div>
      <template v-else>
      <select v-model="sandboxLanguage" aria-label="代码语言">
        <option value="python">Python</option>
        <option value="javascript">JavaScript</option>
        <option value="go">Go</option>
      </select>
      <label class="field-label">执行超时
        <select v-model.number="sandboxTimeout" aria-label="执行超时时间">
          <option :value="5">5 秒</option>
          <option :value="10">10 秒</option>
          <option :value="20">20 秒</option>
          <option :value="30">30 秒</option>
        </select>
      </label>
      <textarea v-model="sandboxCode" class="code-input" aria-label="要执行的代码" placeholder="输入要执行的代码" spellcheck="false"></textarea>
       <p class="hint">超时时间最长 30 秒，默认 10 秒。</p>
       <LoadingState v-if="panelStates.sandbox.loading" label="正在执行代码..." />
       <ErrorState v-else-if="panelStates.sandbox.error" :message="panelStates.sandbox.error" @retry="executeSandboxCode" />
       <p v-if="!sandboxCode.trim()" class="hint">请先输入要执行的代码，运行按钮才会启用。</p>
       <div class="actions">
         <button type="button" class="primary" :disabled="panelStates.sandbox.loading || !sandboxCode.trim()" @click="executeSandboxCode">运行代码</button>
       </div>
      <div v-if="sandboxResult && !panelStates.sandbox.error" class="sandbox-result" aria-live="polite">
        <div class="sandbox-result-head">
          <h3>执行结果</h3>
          <span class="sandbox-status" :class="{ failed: !sandboxResult.success }">
            {{ sandboxResult.success ? '执行成功' : '执行失败' }}
          </span>
        </div>
        <dl class="sandbox-metrics">
          <div>
            <dt>退出码</dt>
            <dd>{{ sandboxExitCode }}</dd>
          </div>
          <div>
            <dt>耗时</dt>
            <dd>{{ sandboxExecutionTime }}</dd>
          </div>
          <div>
            <dt>语言</dt>
            <dd>{{ sandboxLanguageLabel }}</dd>
          </div>
        </dl>
        <section class="sandbox-output-section">
          <h4>标准输出</h4>
          <details
            v-if="sandboxOutput"
            class="result-text-block"
            :open="!sandboxOutputIsLong"
          >
            <summary>{{ sandboxOutputIsLong ? '展开 / 收起输出' : '输出内容' }}（{{ sandboxOutput.length }} 字符）</summary>
            <pre>{{ sandboxOutput }}</pre>
          </details>
          <p v-else class="hint">无标准输出</p>
        </section>
        <section v-if="sandboxError" class="sandbox-output-section">
          <h4>错误输出</h4>
          <details
            class="result-text-block error-output"
            :open="!sandboxErrorIsLong"
          >
            <summary>{{ sandboxErrorIsLong ? '展开 / 收起错误' : '错误内容' }}（{{ sandboxError.length }} 字符）</summary>
            <pre>{{ sandboxError }}</pre>
          </details>
        </section>
        <p v-if="!sandboxOutput && !sandboxError" class="hint">本次执行没有输出内容。</p>
      </div>
      </template>
    </section>
    </div>
    </div>

    <div v-if="pendingConfirm" class="confirm-backdrop" role="presentation" @click.self="resolveConfirm(false)">
      <div class="confirm-dialog" role="alertdialog" aria-modal="true" aria-labelledby="confirm-title">
        <h3 id="confirm-title">请确认</h3>
        <p>{{ pendingConfirm.message }}</p>
        <div class="actions">
          <button type="button" @click="resolveConfirm(false)">取消</button>
          <button type="button" class="primary" @click="resolveConfirm(true)">确定</button>
        </div>
      </div>
    </div>
  </main>
</template>

<script setup>
import { computed, reactive, ref, watch } from 'vue'
import { api } from '@/utils/api/index'
import { useUserStore } from '@/stores/user'
import { useApiKeyStore } from '@/stores/apikey'
import LoadingState from '@/components/LoadingState.vue'
import ErrorState from '@/components/ErrorState.vue'

const tabs = [
  { id: 'vision', label: '视觉工具', description: '分析图片与提取文字' },
  { id: 'knowledge', label: '知识库', description: '管理与检索参考文档（需管理员）', requiresAdmin: true },
  { id: 'sandbox', label: '代码沙箱', description: '运行代码片段（需管理员）', requiresAdmin: true },
  { id: 'skills', label: 'Skills/技能', description: '管理可复用技能' },
  { id: 'host', label: 'Agent Host/主机会话', description: '查看会话与执行状态' }
]
const activeTab = ref('vision')
const userStore = useUserStore()
const apiKeyStore = useApiKeyStore()
const canManageAicloud = computed(() => userStore.isAdmin)
const activeRequiresAdmin = computed(() => Boolean(tabs.find(tab => tab.id === activeTab.value)?.requiresAdmin))
const permissionDenied = computed(() => activeRequiresAdmin.value && !canManageAicloud.value)

function permissionMessage() {
  return '知识库与代码沙箱需要管理员权限，请联系管理员升级账户权限后再使用。'
}

function navigateTabs(event, id) {
  const index = tabs.findIndex(tab => tab.id === id)
  let next
  if (event.key === 'ArrowDown' || event.key === 'ArrowRight') next = (index + 1) % tabs.length
  else if (event.key === 'ArrowUp' || event.key === 'ArrowLeft') next = (index + tabs.length - 1) % tabs.length
  else if (event.key === 'Home') next = 0
  else if (event.key === 'End') next = tabs.length - 1
  else return
  event.preventDefault()
  activeTab.value = tabs[next].id
  event.currentTarget.parentElement.querySelectorAll('[role="tab"]')[next].focus()
}
const busy = ref(false)
const result = ref('')
const visionFile = ref(null)
const visionPrompt = ref('请详细描述这张图片的内容')
const lastVisionOperation = ref('analyze')
const hostStatusMap = { active: '运行中', paused: '已暂停', cancelled: '已取消' }
function hostStatusLabel(status) {
  return hostStatusMap[status] || status || '未知'
}
const skills = ref([])
const hosts = ref([])
const hostActions = ref('')
const skillsActionError = ref('')
const hostActionError = ref('')
const knowledgeDocs = ref([])
const knowledgeQuery = ref('')
const knowledgeSearchResults = ref([])
const knowledgeSearched = ref(false)
const knowledgeSearching = ref(false)
const knowledgeActionError = ref('')
const failedKnowledgeDocs = computed(() =>
  knowledgeDocs.value.filter(doc => doc.status === 'failed')
)
const sandboxLanguage = ref('python')
const sandboxCode = ref('')
const sandboxResult = ref(null)
const sandboxTimeout = ref(10)
const SANDBOX_LANGUAGE_LABELS = { python: 'Python', javascript: 'JavaScript', go: 'Go' }
const sandboxText = value => {
  if (value == null) return ''
  if (typeof value === 'string') return value
  try {
    return JSON.stringify(value, null, 2)
  } catch {
    return String(value)
  }
}
const sandboxOutput = computed(() => sandboxText(sandboxResult.value?.output))
const sandboxError = computed(() => sandboxText(sandboxResult.value?.error))
const isLongSandboxText = text => text.length > 1200 || (text.match(/\n/g)?.length || 0) >= 20
const sandboxOutputIsLong = computed(() => isLongSandboxText(sandboxOutput.value))
const sandboxErrorIsLong = computed(() => isLongSandboxText(sandboxError.value))
const sandboxExitCode = computed(() => {
  const exitCode = sandboxResult.value?.exit_code
  return exitCode == null ? '—' : String(exitCode)
})
const sandboxExecutionTime = computed(() => {
  const seconds = Number(sandboxResult.value?.execution_time)
  return Number.isFinite(seconds) ? `${seconds.toFixed(2)} 秒` : '—'
})
const sandboxLanguageLabel = computed(() => {
  const language = sandboxResult.value?.language || sandboxLanguage.value
  return SANDBOX_LANGUAGE_LABELS[language] || language
})
const skill = ref({ name: '', category: 'other', description: '', content: '' })
// 与后端 custom_skill_manager._validate_name 保持一致：首字符为字母或汉字。
const SKILL_NAME_PATTERN = /^\p{L}[\p{L}\p{N}_-]{0,63}$/u
const skillNameValid = computed(() => SKILL_NAME_PATTERN.test(skill.value.name.trim()))
const loadedPanels = new Set()
const panelStates = reactive({
  vision: { loading: false, error: '' },
  sandbox: { loading: false, error: '' },
  skills: { loading: false, error: '' },
  host: { loading: false, error: '' },
  knowledge: { loading: false, error: '' }
})

// 预览环境常把页面放进不带 allow-modals 的 iframe，window.confirm 会静默返回 false，
// 删除按钮因此看起来「点了没反应」。用页面内对话框替代，保证任何环境都能确认。
const pendingConfirm = ref(null)
let confirmResolver = null
function requestConfirm(message) {
  pendingConfirm.value = { message }
  return new Promise(resolve => { confirmResolver = resolve })
}
function resolveConfirm(result) {
  pendingConfirm.value = null
  const resolve = confirmResolver
  confirmResolver = null
  resolve?.(result)
}

function setVisionFile(event) { visionFile.value = event.target.files?.[0] || null }
function dropVisionFile(event) {
  visionFile.value = event.dataTransfer.files?.[0] || null
}

function dropKnowledgeFile(event) {
  uploadKnowledge({ target: { files: event.dataTransfer.files, value: '' } })
}

async function runVision(operation) {
  if (panelStates.vision.loading) return
  if (!visionFile.value) {
    panelStates.vision.error = '请先选择一张图片再开始处理。'
    return
  }
  lastVisionOperation.value = operation
  panelStates.vision.loading = true
  panelStates.vision.error = ''
  result.value = ''
  try {
    const apiKeyToken = apiKeyStore.siliconflowKey?.token
    const calls = {
      analyze: () => api.analyzeImage(visionFile.value, visionPrompt.value, undefined, apiKeyToken),
      ocr: () => api.recognizeImageText(visionFile.value, apiKeyToken),
      code: () => api.generateCodeFromImage(visionFile.value, visionPrompt.value, apiKeyToken),
      safety: () => api.checkImageSafety(visionFile.value, apiKeyToken)
    }
    result.value = JSON.stringify(await calls[operation](), null, 2)
  } catch (error) {
    panelStates.vision.error = error.message || '图片处理失败，请重试。'
  } finally { panelStates.vision.loading = false }
}

async function loadSkills(force = false) {
  if (loadedPanels.has('skills') && !force) return
  panelStates.skills.loading = true
  panelStates.skills.error = ''
  try {
    const [custom, workspace] = await Promise.all([
      api.listSkills(),
      typeof api.listWorkspaceSkills === 'function'
        ? api.listWorkspaceSkills().catch(() => [])
        : []
    ])
    const customSkills = (Array.isArray(custom) ? custom : []).map(item => ({
      ...item,
      source: 'user'
    }))
    const names = new Set(customSkills.map(item => item.name))
    const builtinSkills = (Array.isArray(workspace) ? workspace : [])
      .filter(item => item?.name && !names.has(item.name))
      .map(item => ({ ...item, category: '内置', source: 'workspace' }))
    skills.value = [...customSkills, ...builtinSkills]
    loadedPanels.add('skills')
  } catch (error) {
    panelStates.skills.error = error.message || 'Skills/技能加载失败，请重试。'
  } finally { panelStates.skills.loading = false }
}
async function saveSkill() {
  skillsActionError.value = ''
  busy.value = true
  try {
    const payload = {
      ...skill.value,
      name: skill.value.name.trim(),
      content: skill.value.content.trim(),
      description: skill.value.description.trim()
    }
    await api.uploadSkill(payload)
    skill.value = { name: '', category: 'other', description: '', content: '' }
    // 上传后强制回源，否则命中已加载缓存时新 Skill 不会出现在列表中。
    await loadSkills(true)
  } catch (error) {
    skillsActionError.value = error?.message || '上传 Skill/技能失败，请重试。'
  } finally {
    busy.value = false
  }
}
async function removeSkill(name) {
  if (!(await requestConfirm(`确认删除 Skill「${name}」吗？`))) return
  skillsActionError.value = ''
  try {
    await api.deleteSkill(name)
    await loadSkills(true)
  } catch (error) {
    skillsActionError.value = error?.message || '删除 Skill/技能失败，请重试。'
  }
}
async function loadHosts(force = false) {
  if (loadedPanels.has('host') && !force) return
  panelStates.host.loading = true
  panelStates.host.error = ''
  try {
    hosts.value = await api.listAgentHostSessions()
    loadedPanels.add('host')
  } catch (error) {
    panelStates.host.error = error.message || 'Agent Host/主机会话加载失败，请重试。'
  } finally { panelStates.host.loading = false }
}
async function controlHost(sessionId, action) {
  hostActionError.value = ''
  try {
    await api.controlAgentHostSession(sessionId, action)
    await loadHosts(true)
  } catch (error) {
    hostActionError.value = error?.message || '操作 Agent Host/主机会话失败，请重试。'
  }
}
async function readActions(sessionId) {
  hostActionError.value = ''
  try {
    hostActions.value = JSON.stringify(await api.getAgentHostActions(sessionId), null, 2)
  } catch (error) {
    hostActionError.value = error?.message || '读取待执行动作失败，请重试。'
  }
}
async function loadKnowledgeDocs(force = false) {
  if (!canManageAicloud.value) return
  if (loadedPanels.has('knowledge') && !force) return
  panelStates.knowledge.loading = true
  panelStates.knowledge.error = ''
  try {
    const response = await api.listKnowledgeDocs()
    knowledgeDocs.value = Array.isArray(response) ? response : response?.docs || []
    loadedPanels.add('knowledge')
  } catch (error) {
    panelStates.knowledge.error = error.message || '知识库加载失败，请重试。'
  } finally { panelStates.knowledge.loading = false }
}
async function uploadKnowledge(event) {
  const file = event.target.files?.[0]
  if (!file) return
  knowledgeActionError.value = ''
  busy.value = true
  try {
    await api.uploadKnowledge(file)
    await loadKnowledgeDocs(true)
  } catch (error) {
    knowledgeActionError.value = error?.message || '向量化失败，请重试。'
    // 失败记录本身也会落库，刷新后让用户看到具体失败原因，而不是只剩一条提示。
    await loadKnowledgeDocs(true)
  } finally {
    busy.value = false
    event.target.value = ''
  }
}
async function removeKnowledgeDoc(id) {
  if (!(await requestConfirm('确认删除这份知识库文档吗？'))) return
  knowledgeActionError.value = ''
  try {
    await api.deleteKnowledgeDoc(id)
    await loadKnowledgeDocs(true)
  } catch (error) {
    knowledgeActionError.value = error?.message || '删除文档失败，请重试。'
  }
}
async function retryKnowledgeDoc(doc) {
  knowledgeActionError.value = ''
  busy.value = true
  try {
    await api.retryKnowledgeDoc(doc.id)
    await loadKnowledgeDocs(true)
  } catch (error) {
    knowledgeActionError.value = error?.message || '重试文档处理失败，请稍后再试。'
    await loadKnowledgeDocs(true)
  } finally {
    busy.value = false
  }
}
async function clearFailedKnowledgeDocs() {
  if (!failedKnowledgeDocs.value.length) return
  if (!(await requestConfirm(`确认删除 ${failedKnowledgeDocs.value.length} 份处理失败的文档吗？`))) return
  knowledgeActionError.value = ''
  busy.value = true
  try {
    for (const doc of failedKnowledgeDocs.value) {
      await api.deleteKnowledgeDoc(doc.id)
    }
    await loadKnowledgeDocs(true)
  } catch (error) {
    knowledgeActionError.value = error?.message || '清理失败文档失败，请重试。'
  } finally {
    busy.value = false
  }
}
async function searchKnowledge() {
  const query = knowledgeQuery.value.trim()
  knowledgeActionError.value = ''
  if (!query) {
    knowledgeSearchResults.value = []
    knowledgeSearched.value = false
    return
  }
  knowledgeSearching.value = true
  try {
    // 页面展示的是 aicloud 知识库文档，检索必须走同一套分块索引（/aicloud/knowledge/search）。
    // 根级 api.searchKnowledge 指向 /agent/knowledge/search（knowledge_entries 表），与上传数据不同源。
    const payload = await api.aicloud.searchKnowledge(query)
    knowledgeSearchResults.value = payload?.results || []
    knowledgeSearched.value = true
  } catch (error) {
    knowledgeSearchResults.value = []
    knowledgeSearched.value = false
    knowledgeActionError.value = error?.message || '搜索知识库失败，请重试。'
  } finally {
    knowledgeSearching.value = false
  }
}
async function executeSandboxCode() {
  if (!canManageAicloud.value) {
    panelStates.sandbox.error = permissionMessage()
    return
  }
  if (!sandboxCode.value.trim()) {
    panelStates.sandbox.error = '请先输入要执行的代码。'
    return
  }
  panelStates.sandbox.loading = true
  panelStates.sandbox.error = ''
  sandboxResult.value = null
  try {
    const response = await api.executeCode(sandboxCode.value, sandboxLanguage.value, sandboxTimeout.value)
    sandboxResult.value = response && typeof response === 'object'
      ? response
      : {
          success: false,
          output: '',
          error: sandboxText(response) || '未返回可识别的执行结果',
          exit_code: null,
          execution_time: null,
          language: sandboxLanguage.value
        }
  } catch (error) {
    panelStates.sandbox.error = error.message || '代码执行失败，请重试。'
  } finally { panelStates.sandbox.loading = false }
}

watch(activeTab, tab => {
  if (!canManageAicloud.value && tabs.find(item => item.id === tab)?.requiresAdmin) return
  const loaders = { skills: loadSkills, host: loadHosts, knowledge: loadKnowledgeDocs }
  loaders[tab]?.()
}, { immediate: true })
</script>

<style scoped>
.capability-page {
  flex: 1;
  min-height: 0;
  padding: 28px;
  overflow-x: hidden;
  overflow-y: auto;
  -webkit-overflow-scrolling: touch;
  overscroll-behavior: contain;
  background: var(--surface-app);
  color: var(--content-primary);
  box-sizing: border-box;
}
.page-header, .panel-title, .list-row { display: flex; align-items: center; gap: 16px; }
.page-header { margin: 0 auto 24px; max-width: 1100px; }
.page-header h1, h2 { margin: 0; }
.page-header p { margin: 6px 0 0; color: var(--content-secondary); }
.back, .tabs button, button { min-height: 40px; border: 1px solid var(--control-border); border-radius: var(--radius-control); padding: 8px 14px; background: var(--surface-subtle); color: inherit; cursor: pointer; transition: background var(--motion-fast), border-color var(--motion-fast), color var(--motion-fast); }
.back:hover, .tabs button:hover, button:hover:not(:disabled) { border-color: var(--control-border-focus); color: var(--accent-primary); }
.back:focus-visible, .tabs button:focus-visible, button:focus-visible, input:focus-visible, textarea:focus-visible, select:focus-visible { outline: 2px solid var(--focus-ring-color); outline-offset: 2px; }
.back:disabled, button:disabled { cursor: not-allowed; opacity: 0.55; }
.capability-layout { max-width: 1100px; margin: auto; display: grid; grid-template-columns: 220px minmax(0, 1fr); gap: 28px; align-items: start; }
.tabs { display: flex; flex-direction: column; gap: 8px; }
.tabs button { text-align: left; padding: 14px 16px; border-color: transparent; background: transparent; overflow-wrap: break-word; }
.tabs button span { display: block; font-weight: 600; }
.tabs button small { display: block; margin-top: 6px; color: var(--content-secondary); font-size: 12px; line-height: 1.5; overflow-wrap: break-word; }
.panel-content { min-width: 0; }
.panel-content:focus-visible { outline: 2px solid var(--focus-ring-color); outline-offset: 2px; border-radius: var(--radius-card); }
.panel-description { color: var(--content-secondary); font-size: 14px; line-height: 1.7; margin: 10px 0 24px; }
.permission-notice { border: 1px solid var(--control-border); border-radius: var(--radius-card); padding: 20px; background: var(--surface-subtle); }
.permission-notice strong { display: block; margin-bottom: 8px; }
.permission-notice p { margin: 0; color: var(--content-secondary); line-height: 1.7; }
.field-label { display: block; font-size: 14px; font-weight: 500; }
.form-grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 4px 16px; }
.full-width { grid-column: 1 / -1; }
.search-form { display: flex; align-items: center; gap: 12px; }
.search-form input { min-width: 0; }
.search-form button { flex-shrink: 0; }
button.primary { background: var(--accent-primary); color: #fff; border-color: var(--accent-primary); }
button.primary:hover:not(:disabled) { color: #fff; filter: brightness(1.08); }
.tabs button.active { color: var(--accent-primary); border-color: var(--accent-primary); background: var(--surface-app); }
.panel { max-width: 1100px; margin: auto; padding: 24px; border: 1px solid var(--control-border); border-radius: var(--radius-card); background: var(--surface-subtle); box-shadow: var(--shadow-sm); }
.panel-title { justify-content: space-between; margin-bottom: 18px; }
input, textarea, select { width: 100%; box-sizing: border-box; padding: 10px; margin: 12px 0; border: 1px solid var(--control-border); border-radius: var(--radius-control); background: var(--surface-app); color: inherit; }
textarea { min-height: 100px; resize: vertical; }
.actions { display: flex; gap: 8px; flex-wrap: wrap; margin: 12px 0; }
.list-row { justify-content: space-between; padding: 18px 0; border-top: 1px solid var(--control-border); overflow-wrap: break-word; }
.list-row button { flex-shrink: 0; }
.doc-error { display: block; margin-top: 4px; color: var(--status-danger); font-size: 12px; }
.doc-badge {
  display: inline-block;
  margin-left: 8px;
  padding: 1px 6px;
  border-radius: var(--radius-pill);
  background: rgba(239, 68, 68, 0.12);
  color: var(--status-danger);
  font-size: 12px;
}
.list-row.column { align-items: flex-start; flex-direction: column; }
pre { overflow: auto; overflow-wrap: anywhere; padding: 20px; border-radius: var(--radius-control); background: #111827; color: #d1fae5; white-space: pre-wrap; font-size: 13px; line-height: 1.8; }
.empty { color: var(--content-secondary); padding: 36px 16px; text-align: center; background: var(--surface-app); border-radius: var(--radius-control); margin-top: 20px; }
.hint { margin: 8px 0 0; color: var(--content-muted); font-size: 13px; }
.action-error { margin: 8px 0 0; color: var(--status-danger); font-size: 13px; }
.search-results { margin: 12px 0 20px; }
.search-results h3 { margin: 0 0 8px; }
.result-row { padding: 14px 0; border-top: 1px solid var(--control-border); white-space: pre-wrap; overflow-wrap: anywhere; line-height: 1.7; }
.sandbox-result { margin-top: 20px; padding: 18px; border: 1px solid var(--control-border); border-radius: var(--radius-card); background: var(--surface-app); }
.sandbox-result-head { display: flex; align-items: center; justify-content: space-between; gap: 12px; }
.sandbox-result h3 { margin: 0; font-size: 16px; }
.sandbox-status { padding: 3px 10px; border-radius: var(--radius-pill); background: var(--status-success-bg, rgba(22, 163, 74, 0.12)); color: var(--status-success, #16a34a); font-size: 12px; font-weight: 600; }
.sandbox-status.failed { background: rgba(220, 38, 38, 0.12); color: var(--status-danger, #dc2626); }
.sandbox-metrics { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 10px; margin: 16px 0; }
.sandbox-metrics div { padding: 10px 12px; border: 1px solid var(--control-border); border-radius: var(--radius-control); background: var(--surface-subtle); }
.sandbox-metrics dt { color: var(--content-muted); font-size: 12px; }
.sandbox-metrics dd { margin: 4px 0 0; color: var(--content-primary); font-weight: 600; overflow-wrap: anywhere; }
.sandbox-output-section { margin-top: 16px; }
.sandbox-output-section h4 { margin: 0 0 8px; font-size: 14px; }
.result-text-block { border: 1px solid var(--control-border); border-radius: var(--radius-control); overflow: hidden; background: var(--surface-subtle); }
.result-text-block summary { padding: 10px 12px; color: var(--content-secondary); font-size: 13px; cursor: pointer; user-select: none; }
.result-text-block summary:hover { color: var(--accent-primary); }
.result-text-block pre { max-height: 320px; margin: 0; border-radius: 0; }
.result-text-block.error-output summary { color: var(--status-danger); }
.confirm-backdrop { position: fixed; inset: 0; z-index: 1000; display: flex; align-items: center; justify-content: center; padding: 24px; background: rgb(15 23 42 / 55%); }
.confirm-dialog { width: min(420px, 100%); padding: 24px; border: 1px solid var(--control-border); border-radius: var(--radius-card); background: var(--surface-raised); box-shadow: var(--shadow-md); }
.confirm-dialog h3 { margin: 0 0 10px; }
.confirm-dialog p { margin: 0; color: var(--content-secondary); line-height: 1.7; }
.confirm-dialog .actions { justify-content: flex-end; margin-bottom: 0; }
.code-input { min-height: 220px; font-family: monospace; }
.drop-zone { position: relative; display: flex; flex-direction: column; gap: 10px; align-items: center; justify-content: center; min-height: 140px; margin: 20px 0; padding: 20px; text-align: center; overflow-wrap: break-word; border: 1px dashed var(--control-border); border-radius: var(--radius-card); color: var(--content-secondary); background: var(--surface-app); cursor: pointer; transition: border-color var(--motion-fast), color var(--motion-fast), background var(--motion-fast); }
.drop-zone strong { color: var(--content-primary); max-width: 100%; }
.drop-zone span { font-size: 13px; }
.drop-zone:hover, .drop-zone:focus-within { border-color: var(--control-border-focus); color: var(--accent-primary); background: var(--surface-subtle); }
.drop-zone input { position: absolute; width: 1px; height: 1px; padding: 0; margin: -1px; overflow: hidden; clip: rect(0, 0, 0, 0); white-space: nowrap; border: 0; }
@media (max-width: 900px) {
  .capability-layout { grid-template-columns: minmax(0, 1fr); gap: 16px; }
  .tabs { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 6px; }
  .tabs button { padding: 10px; min-height: 44px; }
  .tabs button small { display: none; }
  .form-grid { grid-template-columns: minmax(0, 1fr); }
  .sandbox-metrics { grid-template-columns: minmax(0, 1fr); }
  .actions { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); width: 100%; }
  .actions button { min-width: 0; padding: 10px 6px; }
}
@media (max-width: 600px) {
  .capability-page { padding: 16px; }
  .panel { padding: 16px; }
  .page-header { align-items: flex-start; flex-direction: column; }
  .list-row { align-items: flex-start; flex-direction: column; }
  .drop-zone { min-height: 120px; padding: 16px; }
}
</style>
