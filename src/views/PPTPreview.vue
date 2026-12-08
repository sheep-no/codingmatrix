<template>
  <div class="ppt-preview-page">
    <!-- 页面头部 -->
    <header class="page-header">
      <button class="back-btn" type="button" aria-label="返回 PPT 生成页" @click="goBack">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M19 12H5M12 19l-7-7 7-7"/>
        </svg>
        返回
      </button>
      <div class="header-title">
        <span class="title-icon" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
            <path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/>
            <polyline points="14 2 14 8 20 8"/>
            <line x1="16" y1="13" x2="8" y2="13"/>
            <line x1="16" y1="17" x2="8" y2="17"/>
            <polyline points="10 9 9 9 8 9"/>
          </svg>
        </span>
        <span class="title-text">
          <span class="title-name">PPT 预览</span>
          <span class="title-sub">核对页面结构并下载成品</span>
        </span>
      </div>
      <div class="header-actions">
        <!-- 下载按钮 -->
        <button v-if="showPDFDownload" class="btn btn-secondary" type="button" @click="downloadPDF">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
            <path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/>
            <polyline points="14 2 14 8 20 8"/>
          </svg>
          下载 PDF
        </button>
        <button v-if="pptId" class="btn btn-primary" type="button" @click="downloadPPTX">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
            <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/>
            <polyline points="7 10 12 15 17 10"/>
            <line x1="12" y1="15" x2="12" y2="3"/>
          </svg>
          下载 PPTX
        </button>
      </div>
    </header>

    <div class="preview-workspace">
      <section class="preview-stage" aria-label="幻灯片预览">
        <div v-if="pdfPreview" class="html-preview-container">
          <p class="preview-stage-caption">成品 PDF 预览（静态页面，动画请下载 PPTX 查看）</p>
          <iframe :src="pdfPreview" title="成品 PDF 预览" class="preview-iframe"></iframe>
        </div>
        <div v-else-if="htmlPreview" class="html-preview-container">
          <p class="preview-stage-caption">结构预览：用于核对内容，成品排版请下载文件查看。</p>
          <iframe
            :srcdoc="htmlPreview"
            class="preview-iframe"
            sandbox="allow-scripts"
            frameborder="0"
          ></iframe>
        </div>
        <div v-else-if="slides.length > 0" class="page-content slides-stage">
          <p class="preview-stage-caption">结构预览：用于核对内容，成品排版请下载文件查看。</p>
          <div class="slides-container">
            <div
              v-for="(slide, index) in slides"
              :key="index"
              class="slide-card"
            >
              <div class="slide-header">
                <div class="slide-number">第 {{ slide.page_number || index + 2 }} 页</div>
                <div class="slide-type">{{ slideTypeLabel(slide.type || slide.slide_type) }}</div>
              </div>
              <div class="slide-body">
                <div class="slide-title">{{ slide.title }}</div>
                <div class="slide-content">{{ slideContent(slide) }}</div>
              </div>
            </div>
          </div>
        </div>
        <div v-else-if="isLoading" class="page-content">
          <div class="loading-state">
            <div class="loading-spinner"></div>
            <p>正在加载预览...</p>
          </div>
        </div>
        <div v-else-if="loadError" class="page-content">
          <div class="empty-state" role="alert">
            <p>幻灯片加载失败：{{ loadError }}</p>
            <button class="btn btn-secondary" type="button" :disabled="isLoading" @click="retryLoad">
              {{ isLoading ? '正在重试...' : '重新加载' }}
            </button>
          </div>
        </div>
        <div v-else class="page-content">
          <div class="empty-state">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
              <path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/>
              <polyline points="14 2 14 8 20 8"/>
              <line x1="16" y1="13" x2="8" y2="13"/>
              <line x1="16" y1="17" x2="8" y2="17"/>
              <polyline points="10 9 9 9 8 9"/>
            </svg>
            <p>暂无幻灯片数据</p>
          </div>
        </div>
      </section>

      <aside v-if="qualityReport || deckSlides.length" class="preview-inspector">
    <section v-if="qualityReport" class="quality-report-card">
      <div class="quality-report-heading">
        <strong>生成质量 {{ qualityReport.overall_score }}（规则评分）</strong>
        <span>{{ qualityReport.quality_mode === 'refined' ? '精修模式' : '标准模式' }}</span>
      </div>
      <div class="quality-report-meta">
        大纲版本 v{{ qualityReport.outline_version }} · {{ qualityReport.issues?.length || 0 }} 个问题 ·
        {{ Object.keys(qualityReport.reflow_attempts || {}).length }} 页执行过重排
      </div>
      <div v-if="Object.keys(qualityReport.slide_scores || {}).length" class="quality-slide-scores">
        <span v-for="(score, slideId) in qualityReport.slide_scores" :key="slideId">{{ formatSlideRef(slideId) }} {{ score }} 分</span>
      </div>
      <div v-if="manualReviewSlides.length" class="quality-manual-review">
        需人工复核：{{ manualReviewSlides.map(formatSlideRef).join('、') }}
      </div>
      <div v-if="visualReviewDegraded" class="quality-report-warning" role="alert">
        <p>视觉复审未完成，当前保留规则检查结果。请下载成品人工复核排版、文字和图片。</p>
        <p>请在设置中检查用户模型凭据与服务可用性；渲染失败请联系管理员检查 PDF 渲染依赖。修复后可重新生成并选择精修模式。</p>
        <button class="btn btn-secondary" type="button" @click="router.push('/settings')">检查模型设置</button>
        <button class="btn btn-secondary" type="button" @click="downloadPPTX">下载成品人工复核</button>
      </div>
      <ul v-if="qualityReport.issues?.length" class="quality-report-issues">
        <li v-for="(issue, index) in qualityReport.issues.slice(0, 5)" :key="`${issue.slide_id || 'deck'}-${index}`">
          <strong>{{ formatIssueType(issue.issue_type) }}</strong>
          <span>{{ issue.issue_type === 'vision_review_unavailable' ? '视觉复审未完成，请按上方提示处理。' : `${issue.slide_id ? `${formatSlideRef(issue.slide_id)}：` : ''}${issue.message || formatIssueType(issue.issue_type)}` }}</span>
          <span v-if="issue.fix_action && issue.issue_type !== 'vision_review_unavailable'" class="quality-fix-action">修复动作：{{ formatFixAction(issue.fix_action) }}</span>
        </li>
      </ul>
    </section>

    <section v-if="qualityReport || deckSlides.length" class="quality-report-card slide-edit-panel">
      <strong>修改指定页面</strong>
      <p v-if="editableOutline">基于当前预览的大纲 v{{ qualityReport.outline_version }}，仅修改所选页面内容，保留其他页面内容和顺序。保存为新版本并重新导出整份 PPTX，旧文件仍可下载；配图和排版可能重新计算。</p>
      <p v-else>当前成品没有可编辑的大纲版本，可直接选择页面并用自然语言修改。保存后会导出新文件，旧文件仍可下载。</p>
      <p v-if="outlineError" class="slide-outline-fallback">{{ outlineError }} <button class="btn btn-secondary" @click="loadEditableOutline">重试加载大纲</button></p>
      <p v-else-if="outlineLoading">正在加载对应版本的大纲...</p>
      <template v-if="pageChoices.length">
        <div class="slide-page-picker" role="listbox" aria-label="目标页面">
          <span class="slide-page-picker-label">目标页面</span>
          <div class="slide-page-picker-options">
            <button
              v-for="page in pageChoices"
              :key="page.key"
              type="button"
              class="slide-page-option"
              :class="{ active: selectedPageKey === page.key }"
              :aria-selected="selectedPageKey === page.key"
              :disabled="savingSlide || !!savedVersion"
              @click="selectPage(page)"
            >
              <span>第 {{ page.pageNumber }} 页</span>
              <strong>{{ page.title }}</strong>
            </button>
          </div>
        </div>
        <label>修改指令
          <textarea
            v-model="slideInstruction"
            class="slide-instruction-input"
            maxlength="2000"
            placeholder="例如：把本页标题改成「本周产出与关键指标」；或重写核心结论，突出复购增长"
          ></textarea>
        </label>
        <p class="slide-instruction-hint">指令会按目标字段改写标题、核心结论或正文；下方输入框只需保留最终展示内容，两者留空其一即可。</p>
        <form v-if="editedSlide" @submit.prevent="saveSlide">
          <fieldset :disabled="savingSlide || !!savedVersion">
            <label>标题<input v-model="editedSlide.title" class="slide-title-input" maxlength="300" required></label>
            <label>核心结论<textarea v-model="editedSlide.key_message" class="slide-message-input" maxlength="1000" required></textarea></label>
            <label v-for="(block, index) in editedSlide.content_blocks" :key="index">正文 {{ index + 1 }}
              <textarea v-model="block.content" class="slide-block-input" maxlength="5000"></textarea>
            </label>
            <label>演讲备注<textarea v-model="editedSlide.speaker_notes" maxlength="5000"></textarea></label>
            <label><input v-model="editOptions.auto_images" type="checkbox">自动配图</label>
            <label><input v-model="editOptions.enable_animation" type="checkbox">页面切换动画</label>
          </fieldset>
          <p v-if="editError" role="alert">{{ editError }}</p>
          <div class="slide-edit-actions">
            <button class="btn btn-primary quality-regenerate-btn" :disabled="savingSlide" type="submit">{{ savingSlide ? '正在创建导出任务...' : savedVersion ? '重试导出已保存版本' : '保存修改并导出整份新文件' }}</button>
          </div>
        </form>
        <form v-else-if="directModifyAvailable" @submit.prevent="saveDirectModify">
          <p class="slide-instruction-hint">说明当前成品没有可编辑大纲，修改会直接应用到所选页并导出新文件。</p>
          <p v-if="editError" role="alert">{{ editError }}</p>
          <div class="slide-edit-actions">
            <button class="btn btn-primary quality-regenerate-btn" :disabled="savingSlide" type="submit">{{ savingSlide ? '正在创建导出任务...' : '按指令修改并导出新文件' }}</button>
          </div>
        </form>
        <div v-if="exportTask" class="slide-export-status" role="status">
          <p v-if="exportTask.status === 'completed'">新版本已导出，旧文件仍可下载。</p>
          <p v-else-if="exportTask.status === 'failed'" role="alert">{{ exportTask.message || '导出失败，请重试' }}</p>
          <p v-else>正在导出新版本：{{ exportTask.message || `${exportTask.progress ?? 0}%` }}</p>
          <button v-if="exportTask.status === 'completed'" class="btn btn-primary slide-open-version" type="button" @click="openExportedVersion">查看新版本</button>
        </div>
      </template>
    </section>
      </aside>
    </div>
  </div>
</template>

<script setup>
import { computed, nextTick, ref, onMounted, onBeforeUnmount } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { api } from '@/utils/api/index'
import { ElMessage } from 'element-plus'
import { useApiKeyStore } from '@/stores/apikey'

const route = useRoute()
const router = useRouter()
const apiKeyStore = useApiKeyStore()

const pptId = route.params.id
const slides = ref([])
const htmlPreview = ref('')
const pdfPreview = ref('')
let disposed = false
const showPDFDownload = ref(false)
const isLoading = ref(true)
const loadError = ref('')
const qualityReport = ref(null)
const visualReviewDegraded = computed(() => !!qualityReport.value?.degraded_stage ||
  qualityReport.value?.issues?.some(issue => issue.issue_type === 'vision_review_unavailable'))
const editableOutline = ref(null)
const outlineError = ref('')
const outlineLoading = ref(false)
const deckSlides = ref([])
const selectedPageKey = ref('')
const editedSlide = ref(null)
const directModifyAvailable = computed(() => !!selectedPage.value && !editedSlide.value)
const savingSlide = ref(false)
const savedVersion = ref(null)
const editError = ref('')
const slideInstruction = ref('')
const exportTask = ref(null)
let exportTimer = null
let exportTaskId = ''
const editOptions = ref({ auto_images: true, enable_animation: true })

const SLIDE_TYPE_LABELS = {
  cover: '封面',
  title: '封面',
  agenda: '目录',
  section: '章节',
  key_points: '要点',
  content: '内容',
  image_text: '图文',
  data: '数据',
  comparison: '对比',
  timeline: '时间线',
  process: '流程',
  summary: '总结',
  closing: '结束',
  chart: '数据'
}
function slideTypeLabel(type) {
  return SLIDE_TYPE_LABELS[type] || type || '内容'
}

function formatSlideRef(slideId) {
  if (!slideId) return ''
  const text = String(slideId)
  if (/cover|title/i.test(text) && !/\d/.test(text)) return '封面'
  // 大纲页 id 可能是 ``slide-3-2`` 这类去重后缀，尾数不等于成品页号。
  // 成品由渲染器单独生成封面，因此内容页页号 = 大纲 position + 2。
  const page = editableOutline.value?.slides?.find(item => item.id === text)
  if (page && Number.isInteger(page.position)) return `第 ${page.position + 2} 页`
  const match = text.match(/(\d+)\s*$/)
  if (match) return `第 ${Number(match[1])} 页`
  return '该页'
}

const pageChoices = computed(() => {
  const outlineByPage = new Map(
    (editableOutline.value?.slides || []).map(page => [page.position + 2, page]),
  )
  if (deckSlides.value.length) {
    const startsWithCover = deckSlides.value.some((slide, index) =>
      slide.is_cover
      || ['cover', 'title'].includes(String(slide.type || slide.slide_type || '').toLowerCase())
      || Number(slide.page_number) === 1
      || index === 0 && Number(slide.page_number) === 1,
    )
    return deckSlides.value.map((slide, index) => {
      const pageNumber = Number(slide.page_number) || index + (startsWithCover ? 1 : 2)
      return {
        key: `page-${pageNumber}`,
        pageNumber,
        title: slide.title || `第 ${pageNumber} 页`,
        outlineSlide: outlineByPage.get(pageNumber) || null,
      }
    })
  }
  return (editableOutline.value?.slides || []).map(page => ({
    key: `page-${page.position + 2}`,
    pageNumber: page.position + 2,
    title: page.title || `第 ${page.position + 2} 页`,
    outlineSlide: page,
  }))
})

const selectedPage = computed(() =>
  pageChoices.value.find(page => page.key === selectedPageKey.value) || null,
)

function selectPage(page) {
  selectedPageKey.value = page.key
  const slide = page.outlineSlide
  editedSlide.value = slide ? JSON.parse(JSON.stringify(slide)) : null
  slideInstruction.value = ''
  editError.value = ''
}

function ensurePageSelection() {
  const current = pageChoices.value.find(page => page.key === selectedPageKey.value)
  const page = current || pageChoices.value[0]
  if (page) selectPage(page)
}

function stopExportPolling() {
  if (exportTimer !== null) {
    clearInterval(exportTimer)
    exportTimer = null
  }
}

function exportIdFromTask(task) {
  const result = task?.result
  if (!result) return ''
  if (typeof result === 'string') {
    try {
      return JSON.parse(result).ppt_id || ''
    } catch {
      return ''
    }
  }
  return result.ppt_id || (result.filename ? String(result.filename).replace('.pptx', '') : '')
}

async function refreshExportTask() {
  if (!exportTaskId || typeof api.getTask !== 'function') return
  const task = await api.getTask(exportTaskId)
  if (!task) return
  const status = String(task.status || '').toLowerCase()
  exportTask.value = {
    status: status === 'success' || status === 'completed' ? 'completed' : status === 'failed' || status === 'timeout' ? 'failed' : 'running',
    progress: typeof task.progress === 'number' ? task.progress : exportTask.value?.progress,
    message: task.progress_message || '',
    previewId: exportIdFromTask(task) || (status === 'success' || status === 'completed' ? exportTaskId : ''),
  }
  if (exportTask.value.status !== 'running') {
    stopExportPolling()
    if (exportTask.value.status === 'completed') ElMessage.success('新版本已导出')
  }
}

function startExportTracking(taskId) {
  stopExportPolling()
  exportTaskId = taskId
  exportTask.value = { status: 'running', progress: 0, message: '已提交导出任务', previewId: '' }
  if (typeof api.getTask !== 'function') return
  refreshExportTask().catch(() => {})
  exportTimer = setInterval(() => {
    refreshExportTask().catch(() => {})
  }, 3000)
}

function openExportedVersion() {
  const previewId = exportTask.value?.previewId || exportTaskId
  if (previewId) router.push(`/ppt-preview/${previewId}`)
}

async function loadEditableOutline() {
  outlineError.value = ''
  outlineLoading.value = true
  try {
    const report = qualityReport.value
    if (!report?.outline_id) return
    editableOutline.value = await api.ppt.getOutline(report.outline_id, report.outline_version)
    ensurePageSelection()
  } catch (error) {
    outlineError.value = '对应大纲版本不可用，已切换为直接修改当前成品。'
    editableOutline.value = null
    ensurePageSelection()
  } finally {
    outlineLoading.value = false
  }
}

async function loadDeckPages() {
  loadError.value = ''
  try {
    const data = await api.ppt.getPPTSlides(pptId)
    if (Array.isArray(data?.slides) && data.slides.length) {
      deckSlides.value = data.slides
      if (!slides.value.length) slides.value = data.slides
      ensurePageSelection()
    }
  } catch (error) {
    console.error('加载幻灯片失败：', error)
    if (!slides.value.length) {
      loadError.value = error?.message || '无法获取幻灯片数据'
    }
  } finally {
    isLoading.value = false
  }
}

async function saveSlide() {
  if (savingSlide.value || !editedSlide.value) return
  const slide = editedSlide.value
  const instruction = slideInstruction.value.trim()
  const hasBody = slide.content_blocks.some(block => block.content.trim())
  if (!instruction && (!slide.title.trim() || !slide.key_message.trim() || !hasBody)) {
    editError.value = '请填写页面标题、核心结论和正文'
    return
  }
  savingSlide.value = true
  editError.value = ''
  try {
    const report = qualityReport.value
    const options = {
      ...editOptions.value,
      api_key_token: apiKeyStore.siliconflowKey?.token || null,
      instruction: savedVersion.value ? '' : instruction,
    }
    const task = savedVersion.value
      ? await api.ppt.generateFromOutline(report.outline_id, report.quality_mode, savedVersion.value, options)
      : await api.ppt.regenerateOutlineSlide(report.outline_id, slide.id, report.quality_mode, slide, report.outline_version, options)
    startExportTracking(task.task_id)
  } catch (error) {
    if (error.savedVersion) savedVersion.value = error.savedVersion
    editError.value = error.message
  } finally {
    savingSlide.value = false
  }
}

async function saveDirectModify() {
  if (savingSlide.value || !selectedPage.value) return
  const instruction = slideInstruction.value.trim()
  if (!instruction) {
    editError.value = '请输入修改指令'
    return
  }
  savingSlide.value = true
  editError.value = ''
  try {
    const pageNumber = selectedPage.value.pageNumber
    const prompt = /第\s*\d+\s*页/.test(instruction)
      ? instruction
      : `第${pageNumber}页：${instruction}`
    const result = await api.ppt.modifyPpt(
      pptId,
      prompt,
      apiKeyStore.siliconflowKey?.token || null,
      false,
    )
    if (!result?.success) throw new Error(result?.message || '修改失败')
    exportTaskId = result.task_id || ''
    exportTask.value = {
      status: 'completed',
      progress: 100,
      message: result.message || '',
      previewId: result.task_id || '',
    }
    ElMessage.success('新版本已导出，旧文件仍可下载')
  } catch (error) {
    editError.value = error.message
  } finally {
    savingSlide.value = false
  }
}

function slideContent(slide) {
  if (slide.content_blocks?.length) return slide.content_blocks.map(block => block.content).join('\n')
  return Array.isArray(slide.content) ? slide.content.join('\n') : slide.content
}

async function loadPdfPreview() {
  try {
    const blob = await api.ppt.downloadPDF(pptId)
    if (disposed || blob.type !== 'application/pdf') return false
    pdfPreview.value = URL.createObjectURL(blob)
    showPDFDownload.value = true
    isLoading.value = false
    return true
  } catch {
    return false
  }
}

const manualReviewSlides = computed(() => {
  if (qualityReport.value?.manual_review_slides?.length) {
    return qualityReport.value.manual_review_slides
  }
  const attempts = qualityReport.value?.reflow_attempts || {}
  return [...new Set((qualityReport.value?.issues || [])
    .filter(issue => issue.slide_id && issue.severity === 'high' && attempts[issue.slide_id] >= 2)
    .map(issue => issue.slide_id))]
})

const issueTypeLabels = {
  vision_review_unavailable: '视觉复审未完成',
  vision_review_low_confidence: '视觉复审需人工确认',
  text_overflow: '文本溢出',
  element_overlap: '元素重叠',
  low_contrast: '对比度不足',
  unsafe_margin: '超出安全区',
  image_distortion: '图片变形',
  layout_repetition: '布局重复',
}

const fixActionLabels = {
  reduce_text_or_switch_layout: '缩减文本或切换布局',
  reposition_elements: '重新定位元素',
  adjust_text_color: '调整文字或背景颜色',
  move_into_safe_area: '移入页面安全区',
  preserve_aspect_ratio: '保持图片宽高比',
  switch_layout: '切换页面布局',
}

function formatIssueType(issueType) {
  return issueTypeLabels[issueType] || issueType || '质量问题'
}

function formatFixAction(action) {
  return fixActionLabels[action] || action
}

// 从路由状态获取幻灯片数据（如果存在）
if (route.query.slides) {
  try {
    slides.value = JSON.parse(decodeURIComponent(route.query.slides))
    isLoading.value = false
  } catch (e) {
    console.error('Failed to parse slides from route query:', e)
  }
}

// 加载 HTML 预览
async function loadHtmlPreview() {
  try {
    const html = await api.ppt.previewPPTHtml(pptId)
    if (html) {
      htmlPreview.value = html
      isLoading.value = false
      return true
    }
  } catch (error) {
    console.error('加载 HTML 预览失败：', error)
  }
  return false
}

async function retryLoad() {
  isLoading.value = true
  const hasPreview = await loadPdfPreview() || await loadHtmlPreview()
  if (!hasPreview) {
    await loadDeckPages()
  } else {
    isLoading.value = false
  }
}

async function loadQualityReport() {
  try {
    qualityReport.value = await api.ppt.getQualityReport(pptId)
    if (qualityReport.value?.outline_id) await loadEditableOutline()
  } catch {
    qualityReport.value = null
  }
}

// 下载 PPTX
async function downloadPPTX() {
  try {
    const blob = await api.ppt.downloadPPT(pptId, 'pptx')
    const url = URL.createObjectURL(blob)
    const a = document.createElement('a')
    a.href = url
    a.download = `ppt-${pptId}.pptx`
    document.body.appendChild(a)
    a.click()
    document.body.removeChild(a)
    URL.revokeObjectURL(url)
  } catch {
    ElMessage.error('成品下载失败，请稍后重试或检查登录状态。')
  }
}

// 下载 PDF
async function downloadPDF() {
  try {
    const blob = await api.ppt.downloadPDF(pptId)
    const url = URL.createObjectURL(blob)
    const a = document.createElement('a')
    a.href = url
    a.download = `ppt-${pptId}.pdf`
    document.body.appendChild(a)
    a.click()
    document.body.removeChild(a)
    URL.revokeObjectURL(url)
  } catch (error) {
    console.error('下载失败：', error)
    ElMessage.error('下载失败：' + error.message)
  }
}

function goBack() {
  router.go(-1)
}

onMounted(async () => {
  const quality = loadQualityReport()
  await loadDeckPages()
  await loadPdfPreview() || await loadHtmlPreview()
  await quality
  ensurePageSelection()
  if (route.query.panel === 'edit') {
    if (qualityReport.value || deckSlides.value.length) {
      await nextTick()
      const panel = document.querySelector('.slide-edit-panel')
      panel?.scrollIntoView?.({ behavior: 'smooth', block: 'start' })
      panel?.querySelector('.slide-instruction-input')?.focus?.()
    } else {
      ElMessage.info('没有找到可修改的页面数据，请稍后重试')
    }
  }
})

onBeforeUnmount(() => {
  disposed = true
  stopExportPolling()
  if (pdfPreview.value) URL.revokeObjectURL(pdfPreview.value)
})
</script>

<style scoped>
.slide-edit-panel label { display: block; margin: 10px 0; }
.slide-edit-panel fieldset { padding: 0; border: 0; min-width: 0; }
.slide-edit-panel input:not([type="checkbox"]),
.slide-edit-panel textarea,
.slide-edit-panel select { display: block; box-sizing: border-box; width: 100%; padding: 8px; color: var(--text-primary); background: var(--bg-primary); border: 1px solid var(--border-color); border-radius: var(--radius-control); }
.slide-edit-panel textarea { min-height: 70px; resize: vertical; }
.slide-edit-panel p { line-height: 1.6; overflow-wrap: break-word; }
.slide-page-picker { margin: 12px 0; }
.slide-page-picker-label { display: block; margin-bottom: 6px; font-size: 13px; color: var(--text-secondary); }
.slide-page-picker-options { display: flex; flex-wrap: wrap; gap: 8px; }
.slide-page-option {
  display: flex;
  align-items: baseline;
  gap: 6px;
  max-width: 100%;
  padding: 7px 10px;
  color: var(--text-secondary);
  background: var(--bg-primary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-pill);
  cursor: pointer;
}
.slide-page-option span { font-size: 12px; white-space: nowrap; }
.slide-page-option strong { max-width: 190px; overflow: hidden; font-size: 12px; font-weight: 500; text-overflow: ellipsis; white-space: nowrap; }
.slide-page-option.active { color: var(--primary-color, #409eff); border-color: var(--primary-color, #409eff); background: rgba(64, 158, 255, 0.1); }
.slide-page-option:disabled { cursor: not-allowed; opacity: 0.6; }
.slide-instruction-hint { margin: 4px 0 12px; font-size: 12px; color: var(--text-secondary); }
.slide-outline-fallback { margin: 8px 0; padding: 8px 10px; font-size: 12px; color: var(--text-secondary); background: var(--bg-primary); border: 1px solid var(--border-color); border-radius: var(--radius-control); }
.slide-export-status { margin-top: 12px; padding: 10px 12px; border: 1px solid var(--border-color); border-radius: var(--radius-control); background: var(--bg-primary); }
.slide-export-status p { margin: 0 0 8px; }
.slide-export-status p:last-child { margin-bottom: 0; }
.slide-open-version { width: 100%; }

.slide-edit-actions {
  position: sticky;
  bottom: 0;
  z-index: 2;
  margin-top: 12px;
  padding: 12px 0 4px;
  background: linear-gradient(180deg, transparent, var(--bg-primary) 24%);
}

.quality-report-card {
  margin: 0 0 16px;
  padding: 16px 18px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-card);
  background: var(--bg-primary);
  overflow-wrap: break-word;
}

.quality-report-heading,
.quality-report-meta {
  display: flex;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: 12px;
  word-break: keep-all;
}

.quality-report-meta {
  margin-top: 8px;
  color: var(--text-secondary);
  font-size: 13px;
}

.quality-report-warning {
  margin-top: 8px;
  color: #b45309;
  font-size: 13px;
}

.quality-slide-scores {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  margin-top: 10px;
}

.quality-slide-scores span {
  padding: 4px 8px;
  border-radius: var(--radius-pill);
  background: var(--bg-primary);
  color: var(--text-secondary);
  font-size: 12px;
}

.quality-manual-review {
  margin-top: 10px;
  padding: 8px 10px;
  border-left: 3px solid #dc2626;
  background: rgba(220, 38, 38, 0.08);
  color: #b91c1c;
  font-size: 13px;
  font-weight: 600;
}

.quality-report-issues li {
  margin-top: 8px;
}

.quality-report-issues li > span {
  margin-left: 8px;
}

.quality-fix-action {
  color: var(--text-secondary);
  font-size: 12px;
}

.quality-regenerate-btn {
  margin-top: 0;
  width: 100%;
  border: 0;
  border-radius: var(--radius-control);
  padding: 10px 14px;
  background: var(--color-primary);
  color: #fff;
  cursor: pointer;
}

.ppt-preview-page {
  flex: 1;
  min-height: 0;
  height: 100%;
  display: flex;
  flex-direction: column;
  overflow: hidden;
  background: var(--bg-primary);
  color: var(--text-primary);
}

.page-header {
  display: flex;
  align-items: center;
  justify-content: flex-start;
  min-height: 64px;
  padding: 12px 24px;
  background: var(--surface-app);
  border-bottom: 1px solid var(--border-color);
  flex-wrap: nowrap;
  gap: 16px;
}

.back-btn {
  background: none;
  border: none;
  color: var(--text-primary);
  cursor: pointer;
  padding: 8px;
  border-radius: var(--radius-control);
  transition: background 150ms;
}

.back-btn:hover {
  background: var(--hover-bg);
}

.header-title {
  display: flex;
  align-items: center;
  gap: 12px;
  color: var(--text-primary);
  min-width: 0;
}

.title-icon {
  display: flex;
  align-items: center;
  justify-content: center;
  width: 40px;
  height: 40px;
  flex-shrink: 0;
  border-radius: var(--radius-card);
  background: var(--bg-tertiary);
  color: var(--accent-primary);
}

.title-icon svg {
  width: 24px;
  height: 24px;
}

.title-text {
  display: flex;
  flex-direction: column;
  gap: 2px;
  min-width: 0;
}

.title-name {
  font-size: var(--font-h2-size);
  line-height: var(--font-h2-line);
  font-weight: 600;
}

.title-sub {
  color: var(--text-tertiary);
  font-size: var(--font-small-size);
  line-height: var(--font-small-line);
}

.header-actions {
  display: flex;
  align-items: center;
  gap: 12px;
  flex-wrap: nowrap;
  flex-shrink: 0;
  margin-left: auto;
}

.header-actions .btn {
  display: flex;
  align-items: center;
  gap: 8px;
  padding: 8px 16px;
  border-radius: var(--radius-control);
  font-weight: 500;
  cursor: pointer;
  border: none;
  transition: all var(--motion-fast);
}

.btn-primary {
  background: var(--color-primary);
  color: white;
}

.btn-primary:hover {
  background: var(--color-primary-dark);
}

.btn-secondary {
  background: var(--bg-tertiary);
  color: var(--text-primary);
  border: 1px solid var(--border-color);
}

.btn-secondary:hover {
  background: var(--bg-secondary);
}

.btn svg {
  width: 16px;
  height: 16px;
}

/* HTML 预览容器 */
.preview-workspace {
  flex: 1;
  min-height: 0;
  display: grid;
  grid-template-columns: minmax(0, 1fr) minmax(280px, 360px);
}

.preview-workspace:not(:has(.preview-inspector)) {
  grid-template-columns: 1fr;
}

.preview-stage {
  min-width: 0;
  min-height: 0;
  display: flex;
  flex-direction: column;
  background: var(--bg-tertiary, #111827);
}

.preview-inspector {
  min-width: 0;
  overflow-y: auto;
  padding: 16px;
  border-left: 1px solid var(--border-color);
  background: var(--bg-secondary);
}

.html-preview-container {
  flex: 1;
  display: flex;
  flex-direction: column;
  min-height: 0;
  background: #111827;
  overflow: hidden;
  min-width: 0;
}

.preview-stage-caption {
  margin: 0;
  padding: 10px 16px;
  color: #f3f4f6;
  font-size: 13px;
}

.preview-iframe {
  width: 100%;
  flex: 1;
  min-height: 0;
  border: none;
  background: #fff;
}

.page-content {
  flex: 1;
  padding: 24px;
  overflow-y: auto;
  min-width: 0;
}

.slides-stage {
  background: var(--bg-primary);
}

.slides-stage .preview-stage-caption {
  color: var(--text-secondary);
  padding: 0 0 12px;
}

.slides-container {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(min(500px, 100%), 1fr));
  gap: 24px;
}

.slide-card {
  background: var(--bg-secondary);
  border-radius: var(--radius-card);
  overflow: hidden;
  box-shadow: var(--shadow-sm);
}

.slide-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 12px 16px;
  background: var(--teal-hover);
  color: white;
}

.slide-number {
  font-weight: 600;
  font-size: 14px;
}

.slide-type {
  font-size: 12px;
  padding: 4px 8px;
  background: rgba(255, 255, 255, 0.2);
  border-radius: var(--radius-control);
}

.slide-body {
  padding: 20px;
}

.slide-title {
  font-size: 18px;
  font-weight: 600;
  color: var(--text-primary);
  margin-bottom: 12px;
  word-break: keep-all;
  overflow-wrap: break-word;
}

.slide-content {
  font-size: 14px;
  color: var(--text-secondary);
  line-height: 1.6;
  white-space: pre-line;
  overflow-wrap: break-word;
}

@media (max-width: 960px) {
  .preview-workspace {
    grid-template-columns: 1fr;
    overflow-y: auto;
  }

  .preview-stage {
    min-height: 52vh;
  }

  .preview-inspector {
    border-left: 0;
    border-top: 1px solid var(--border-color);
  }
}

@media (max-width: 600px) {
  .page-header {
    flex-wrap: wrap;
    gap: 12px;
  }

  .title-sub { display: none; }

  .quality-report-heading,
  .quality-report-meta {
    flex-wrap: wrap;
  }

  .page-header { padding: 12px 16px; }
  .header-title { font-size: 16px; }
  .header-actions { width: 100%; justify-content: flex-end; gap: 8px; }
  .header-actions .btn { flex: 1; justify-content: center; padding: 10px 8px; }
  .html-preview-container { min-height: 240px; }
  .page-content { padding: 16px; }
  .quality-report-card { margin: 0 0 12px; padding: 14px 16px; }
  .quality-report-meta { line-height: 1.6; }
  .quality-regenerate-btn { margin: 8px 0 0; }
}

/* 加载状态 */
.loading-state {
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  height: 100%;
  color: var(--text-secondary);
}

.loading-spinner {
  width: 40px;
  height: 40px;
  border: 3px solid var(--border-color);
  border-top-color: var(--color-primary);
  border-radius: 50%;
  animation: spin 1s linear infinite;
  margin-bottom: 16px;
}

@keyframes spin {
  to {
    transform: rotate(360deg);
  }
}

/* 空状态 */
.empty-state {
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  height: 100%;
  color: var(--text-tertiary);
}

.empty-state svg {
  width: 64px;
  height: 64px;
  margin-bottom: 16px;
  color: var(--text-tertiary);
}
</style>
