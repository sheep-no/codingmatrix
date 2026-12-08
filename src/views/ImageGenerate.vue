<template>
  <div class="image-generate-page">
    <header class="page-header">
      <button class="back-btn" @click="goBack">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M19 12H5M12 19l-7-7 7-7"/>
        </svg>
        返回
      </button>
      <div class="header-title">
        <span class="title-icon" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
            <rect x="3" y="3" width="18" height="18" rx="2"/><circle cx="8.5" cy="8.5" r="1.5"/><polyline points="21 15 16 10 5 21"/>
          </svg>
        </span>
        <span class="title-text">
          <h1>AI 绘画</h1>
          <span>描述画面、选择风格，生成你的作品</span>
        </span>
      </div>
      <div class="header-actions">
        <span class="header-hint">基于 Kolors/可图 模型</span>
      </div>
    </header>

    <div class="page-content">
      <!-- 左侧配置面板 -->
      <aside class="config-panel">
        <div class="config-scroll">
        <!-- 模式切换 -->
        <div class="mode-tabs" role="group" aria-label="生成模式">
          <button :class="['mode-tab', { active: mode === 'text2img' }]" :aria-pressed="mode === 'text2img'" :disabled="isGenerating" @click="mode = 'text2img'">文生图</button>
          <button :class="['mode-tab', { active: mode === 'img2img' }]" :aria-pressed="mode === 'img2img'" :disabled="isGenerating" @click="mode = 'img2img'">图生图</button>
        </div>

        <!-- 图生图 - 上传图片 -->
        <div v-if="mode === 'img2img'" class="form-section">
          <label class="form-label">参考图片</label>
          <label class="upload-area" @dragover.prevent @drop.prevent="onDrop">
            <img v-if="previewUrl" :src="previewUrl" class="upload-preview" alt="已选择的参考图片" />
            <div v-else class="upload-placeholder">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
                <rect x="3" y="3" width="18" height="18" rx="2"/><circle cx="8.5" cy="8.5" r="1.5"/><polyline points="21 15 16 10 5 21"/>
              </svg>
              <span>点击或拖拽上传图片</span>
              <span class="upload-hint">支持 JPG、PNG、WEBP，最大 10MB</span>
            </div>
            <input ref="fileInput" type="file" accept="image/jpeg,image/png,image/webp" aria-label="上传参考图片" :disabled="isGenerating" class="file-input" @change="onFileSelect" />
          </label>
          <span v-if="uploadedFile" class="selected-file">{{ uploadedFile.name }}</span>
        </div>

        <!-- Prompt 输入 -->
        <div class="form-section">
          <label class="form-label" for="image-prompt">
            描述 <span class="required">*</span>
          </label>
          <textarea
            id="image-prompt"
            v-model="prompt"
            class="form-textarea"
            placeholder="描述你想要生成的画面..."
            rows="5"
            :disabled="isGenerating"
            :aria-invalid="prompt.length > 2000"
            :aria-describedby="prompt.length >= 1800 ? 'image-prompt-help' : undefined"
          ></textarea>
          <div class="char-count" :class="{ over: prompt.length > 2000 }">
            {{ prompt.length }} / 2000<span v-if="prompt.length > 2000"> · 超出 {{ prompt.length - 2000 }} 字</span>
          </div>
          <p v-if="prompt.length > 2000" id="image-prompt-help" class="prompt-hint over">
            描述最多 2000 字，请精简 {{ prompt.length - 2000 }} 字后再生成。
          </p>
          <p v-else-if="prompt.length >= 1800" id="image-prompt-help" class="prompt-hint">
            接近 2000 字上限，还可输入 {{ 2000 - prompt.length }} 字。
          </p>
        </div>

        <!-- 风格选择 -->
        <div class="form-section">
          <label class="form-label">画面风格</label>
          <div class="style-grid">
            <button
              v-for="s in styles"
              :key="s.value"
              class="style-card"
              type="button"
              :aria-pressed="style === s.value"
              :disabled="isGenerating"
              :class="{ selected: style === s.value }"
              @click="style = s.value"
            >
              <div class="style-preview">
                <img :src="stylePreviews[s.value]" :alt="`${s.name}风格示例`" loading="lazy" />
                <span v-if="style === s.value" class="style-selected-mark" aria-hidden="true">
                  <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3">
                    <polyline points="20 6 9 17 4 12"></polyline>
                  </svg>
                </span>
              </div>
              <span class="style-name">{{ s.name }}</span>
              <span class="style-desc">{{ s.desc }}</span>
            </button>
          </div>
        </div>

        <!-- 分辨率 -->
        <div class="form-section">
          <label class="form-label" for="image-resolution">分辨率</label>
          <select id="image-resolution" v-model="resolution" class="form-select" :disabled="isGenerating">
            <option v-if="mode === 'img2img'" value="keep">保持原图</option>
            <option v-for="option in resolutionOptions" :key="option.value" :value="option.value">{{ option.label }}</option>
          </select>
        </div>

        <!-- 高级选项 -->
        <details class="form-section advanced-options">
          <summary class="form-label">高级选项 <span>步数、强度与随机种子</span></summary>
          <div class="advanced-group">
            <div class="slider-item">
              <div class="slider-header">
                <span>步数</span>
                <span class="slider-value">{{ steps }}</span>
              </div>
              <input v-model.number="steps" aria-label="生成步数" type="range" min="10" max="50" :disabled="isGenerating" />
            </div>
            <div v-if="mode === 'text2img'" class="slider-item">
              <div class="slider-header">
                <span>引导系数</span>
                <span class="slider-value">{{ cfgScale }}</span>
              </div>
              <input v-model.number="cfgScale" aria-label="引导系数" type="range" min="1" max="20" step="0.5" :disabled="isGenerating" />
            </div>
            <div v-if="mode === 'img2img'" class="slider-item">
              <div class="slider-header">
                <span>降噪强度</span>
                <span class="slider-value">{{ denoising }}</span>
              </div>
              <input v-model.number="denoising" aria-label="降噪强度" type="range" min="0.1" max="1" step="0.05" :disabled="isGenerating" />
            </div>
            <div class="slider-item">
              <div class="slider-header">
                <span>种子（-1 随机）</span>
                <button class="btn-random" aria-label="随机生成种子" :disabled="isGenerating" @click="seed = Math.floor(Math.random() * 999999999)">
                  <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="14" height="14">
                    <polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/>
                  </svg>
                </button>
              </div>
              <input v-model.number="seed" aria-label="随机种子" type="number" class="seed-input" :disabled="isGenerating" />
            </div>
          </div>
         </details>
         </div>
         <div class="config-footer">
         <!-- 生成按钮 -->
        <button
          class="btn-generate"
          :disabled="!canGenerate || isGenerating"
          @click="handleSmartGenerate"
        >
          <svg v-if="isGenerating" class="loading-spinner" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
            <circle cx="12" cy="12" r="10" stroke-dasharray="60" stroke-dashoffset="60">
              <animate attributeName="stroke-dashoffset" from="60" to="0" dur="1s" repeatCount="indefinite" />
            </circle>
          </svg>
          <span>{{ isGenerating ? '正在生成图片...' : (lastGeneratedImage && prompt.trim() !== originalPrompt ? '基于上一张修改' : '开始生成') }}</span>
        </button>
        
        <!-- 增量修改提示 -->
        <div v-if="lastGeneratedImage && prompt.trim() !== originalPrompt && !isGenerating" class="incremental-hint">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
            <path d="M11 4H4a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7"/><path d="M18.5 2.5a2.121 2.121 0 0 1 3 3L12 15l-4 1 1-4 9.5-9.5z"/>
          </svg>
          <span>检测到已有图片，将使用图生图模式进行修改</span>
        </div>
        
        <!-- 清除参考图片按钮 -->
        <button 
          v-if="lastGeneratedImage && !isGenerating" 
          class="btn-clear-reference"
          @click="clearReference"
        >
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
            <line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/>
          </svg>
          <span>清除参考图片，重新文生图</span>
        </button>

        <TaskFeedbackPanel
          :feedback="taskFeedbackState"
          :connection-status="taskFeedbackConnection"
          :visible="hasTaskFeedback"
          :actions="taskFeedbackActions"
          @action="handleTaskFeedbackAction"
        />
        </div>
      </aside>

      <!-- 右侧结果展示 -->
      <main class="result-panel">
        <div class="result-heading">
          <h2>创作画布</h2>
          <span v-if="generatedImages.length || isGenerating">{{ generatedImages.length ? `${generatedImages.length} 张作品` : '正在创作' }}</span>
        </div>
        <div v-if="error" class="result-error" role="alert">
          <span>{{ error }}</span>
          <button v-if="showResolutionRecovery" type="button" class="btn-resolution-recovery" @click="retryWithDefaultResolution">
            改用 1024 × 1024 重试
          </button>
        </div>
        <div v-if="generatedImages.length === 0 && !isGenerating" class="empty-state">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
            <rect x="3" y="3" width="18" height="18" rx="2"/><circle cx="8.5" cy="8.5" r="1.5"/><polyline points="21 15 16 10 5 21"/>
          </svg>
          <h3>把想象变成画面</h3>
          <p>描述主体、场景和光线，选择喜欢的风格后开始生成。</p>
        </div>

        <div v-if="isGenerating" class="loading-state" role="status">
          <div class="loading-dots">
            <span></span><span></span><span></span>
          </div>
          <p>正在生成图片...</p>
        </div>

        <div v-if="generatedImages.length > 0" class="images-grid">
          <div v-for="(img, idx) in generatedImages" :key="idx" class="image-card">
            <img v-if="!img.loadError" :src="img.url" class="generated-image" :alt="`生成作品 ${idx + 1}`" @error="markCanvasImageFailed(img)" />
            <div v-else class="image-load-error">
              <span>作品图片加载失败</span>
              <button type="button" class="btn-inline-retry" @click="retryCanvasImage(img)">重新加载</button>
            </div>
            <div class="image-actions">
              <button class="btn-icon" title="下载" aria-label="下载图片" @click="downloadImage(img)">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
                  <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/>
                </svg>
              </button>
              <button class="btn-icon" title="作为参考图" aria-label="作为参考图" :disabled="isGenerating" @click="useAsReference(img)">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
                  <polyline points="15 10 20 15 15 20"/><path d="M4 4v7a4 4 0 0 0 4 4h12"/>
                </svg>
              </button>
            </div>
          </div>
        </div>

        <!-- 历史记录 -->
        <div v-if="history.length > 0" class="history-section">
          <div class="history-header">
            <h4>历史记录</h4>
            <div class="history-actions">
              <button v-if="historyHasFailures" class="btn-retry" @click="loadHistory">重试加载</button>
              <button class="btn-clear" @click="clearHistory">清空</button>
            </div>
          </div>
          <div class="history-grid">
            <div v-for="item in history" :key="item.id" class="history-item">
              <div
                v-if="item.loading"
                class="history-loading"
                role="status"
                aria-label="历史图片加载中"
                :style="{ '--history-hue': item.hue }"
              >
                <span class="history-skeleton" aria-hidden="true"></span>
              </div>
              <button
                v-else-if="item.url && !item.failed"
                class="history-preview"
                type="button"
                :aria-label="`在画布查看历史作品：${item.prompt || '未命名'}`"
                @click="showHistoryItem(item)"
              >
                <img
                  :src="item.url"
                  alt="历史生成作品"
                  :loading="item.priority ? 'eager' : 'lazy'"
                  :fetchpriority="item.priority ? 'high' : 'auto'"
                />
              </button>
              <div v-else class="history-load-error">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">
                  <rect x="3" y="3" width="18" height="18" rx="2" />
                  <path d="M9 9l6 6M15 9l-6 6" />
                </svg>
                <button type="button" class="history-retry" @click="retryHistoryItem(item)">加载失败，点击重试</button>
              </div>
              <div class="history-overlay">
                <button class="btn-icon-sm" title="删除" aria-label="删除历史图片" @click="deleteHistory(item.id)">
                  <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
                    <polyline points="3 6 5 6 21 6"/><path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6m3 0V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"/>
                  </svg>
                </button>
              </div>
            </div>
          </div>
        </div>
      </main>
    </div>
  </div>
</template>

<script setup>
  import { ref, computed, watch, onMounted, onUnmounted } from 'vue'
  import { useRouter } from 'vue-router'
  import { useApiKeyStore } from '@/stores/apikey'
  import { useTaskFeedback } from '@/composables/useTaskFeedback'
  import TaskFeedbackPanel from '@/components/TaskFeedbackPanel.vue'
  import { api } from '@/utils/api/index'
  import { ElMessageBox } from 'element-plus'
  import realisticPreview from '@/assets/image-styles/realistic.webp'
  import animePreview from '@/assets/image-styles/anime.webp'
  import digitalArtPreview from '@/assets/image-styles/digital_art.webp'
  import oilPaintingPreview from '@/assets/image-styles/oil_painting.webp'
  import watercolorPreview from '@/assets/image-styles/watercolor.webp'
  import sketchPreview from '@/assets/image-styles/sketch.webp'
  import cyberpunkPreview from '@/assets/image-styles/cyberpunk.webp'
  import fantasyPreview from '@/assets/image-styles/fantasy.webp'

  const router = useRouter()
  const apiKeyStore = useApiKeyStore()
  const IMAGE_SESSION_KEY = 'image-generate-session-v1'
  const SESSION_TTL_MS = 30 * 60 * 1000
  const DEFAULT_RESOLUTION = '720x1280'
  const RECOVERY_RESOLUTION = '1024x1024'
  // 仅保留上游 Kolors 接口实际支持的尺寸，避免提交后才收到 400。
  const resolutionOptions = [
    { value: '720x1280', label: '720 × 1280（推荐，竖版 9:16）' },
    { value: '1024x1024', label: '1024 × 1024（方形）' },
    { value: '768x1024', label: '768 × 1024（竖版 3:4）' },
    { value: '960x1280', label: '960 × 1280（竖版 3:4）' },
    { value: '720x1440', label: '720 × 1440（竖版 1:2）' }
  ]
  const supportedResolutions = new Set(resolutionOptions.map(option => option.value))
  // 首屏缩略图优先并行加载，其余条目在首屏完成后低并发补齐。
  const HISTORY_EAGER_COUNT = 8
  const HISTORY_EAGER_CONCURRENCY = 8
  const HISTORY_RESOURCE_CONCURRENCY = 3
  const HISTORY_DEFERRED_DELAY_MS = 150
  const HISTORY_RESOURCE_TIMEOUT_MS = 8000
  const stylePreviews = {
    realistic: realisticPreview,
    anime: animePreview,
    digital_art: digitalArtPreview,
    oil_painting: oilPaintingPreview,
    watercolor: watercolorPreview,
    sketch: sketchPreview,
    cyberpunk: cyberpunkPreview,
    fantasy: fantasyPreview
  }

  const mode = ref('text2img')
  const prompt = ref('')
  const style = ref('realistic')
  const resolution = ref(DEFAULT_RESOLUTION)
  const steps = ref(25)
  const cfgScale = ref(7.5)
  const denoising = ref(0.7)
  const seed = ref(-1)
  const uploadedFile = ref(null)
  const previewUrl = ref('')
  const isGenerating = ref(false)
  const error = ref('')
  const generatedImages = ref([])
  const taskFeedback = useTaskFeedback('image')
  const taskFeedbackState = taskFeedback.feedback
  const taskFeedbackConnection = taskFeedback.connectionStatus
  const hasTaskFeedback = taskFeedback.hasFeedback
  const history = ref([])
  const lastGeneratedImage = ref(null)  // 保存最后一张生成的图片 { url, prompt }
  const originalPrompt = ref('')  // 保存生成图片时的原始 prompt
  let abortController = null
  let pageUnloading = false
  const objectUrls = new Set()
  let historyObjectUrls = new Set()

  const showResolutionRecovery = computed(() => /image_size|分辨率/i.test(error.value))
  const historyHasFailures = computed(() => history.value.some(item => item.failed))

  function releaseUrls(urls) {
    urls.forEach((url) => {
      URL.revokeObjectURL(url)
      objectUrls.delete(url)
    })
    urls.clear()
  }

  function isGeneratedResource(reference) {
    return typeof reference === 'string'
      && reference
      && !reference.startsWith('data:')
      && !reference.startsWith('blob:')
      && !reference.startsWith('http')
      && (reference.includes('generated_images/') || !reference.includes('/'))
  }

  function filenameOf(reference) {
    return reference.split('?')[0].split('/').pop()
  }

  async function referenceToDisplayUrl(reference, bucket = objectUrls) {
    if (!isGeneratedResource(reference)) return reference
    const filename = filenameOf(reference)
    const blob = await api.kolors.getResourceBlob(filename)
    const url = URL.createObjectURL(blob)
    bucket.add(url)
    return url
  }

  function withTimeout(promise, ms = HISTORY_RESOURCE_TIMEOUT_MS) {
    let timer
    const timeout = new Promise((_, reject) => {
      timer = window.setTimeout(() => reject(new Error('资源加载超时')), ms)
    })
    return Promise.race([promise, timeout]).finally(() => window.clearTimeout(timer))
  }

  function normalizeResolution(value) {
    if (value === 'keep' && mode.value === 'img2img') return 'keep'
    return supportedResolutions.has(value) ? value : DEFAULT_RESOLUTION
  }

  async function mapWithConcurrency(items, limit, mapper) {
    const results = new Array(items.length)
    let nextIndex = 0
    const workers = Array.from({ length: Math.min(limit, items.length) }, async () => {
      while (nextIndex < items.length) {
        const index = nextIndex
        nextIndex += 1
        results[index] = await mapper(items[index], index)
      }
    })
    await Promise.all(workers)
    return results
  }

  async function responseToImages(data, bucket = objectUrls) {
    const references = data?.paths?.length ? data.paths : (data?.images || [])
    const images = await Promise.all(references.map(async reference => ({
      url: await referenceToDisplayUrl(reference, bucket),
      ref: isGeneratedResource(reference) ? filenameOf(reference) : null
    })))
    return images.filter(image => image.url)
  }

  const taskFeedbackActions = computed(() => {
    const status = taskFeedbackState.value.status
    if (status === 'running') return [{ key: 'cancel', label: '取消生成', variant: 'danger' }]
    if (status === 'failed' || status === 'paused') return [{ key: 'retry', label: '重新生成', variant: 'primary' }]
    if (status === 'completed' && generatedImages.value.length) return [{ key: 'download', label: '下载结果', variant: 'primary' }]
    return []
  })

  const styles = [
    { value: 'realistic', name: '写实', desc: '真实光影质感' },
    { value: 'anime', name: '动漫', desc: '二次元插画感' },
    { value: 'digital_art', name: '数字艺术', desc: '数字绘画风格' },
    { value: 'oil_painting', name: '油画', desc: '厚重笔触肌理' },
    { value: 'watercolor', name: '水彩', desc: '轻盈水色晕染' },
    { value: 'sketch', name: '素描', desc: '黑白线稿速写' },
    { value: 'cyberpunk', name: '赛博朋克', desc: '霓虹未来都市' },
    { value: 'fantasy', name: '奇幻', desc: '史诗幻想场景' }
  ]

  const canGenerate = computed(() => {
    if (!prompt.value.trim() || prompt.value.length > 2000) return false
    if (mode.value === 'img2img' && !uploadedFile.value) return false
    return true
  })

  const goBack = () => router.push('/')

  function persistableImages(images) {
    return (images || [])
      .map((img) => {
        if (img?.ref) return { ref: img.ref }
        if (img && typeof img.url === 'string' && !img.url.startsWith('blob:')) return { url: img.url }
        return null
      })
      .filter(Boolean)
  }

  function persistSession() {
    try {
      const lastImage = lastGeneratedImage.value
      sessionStorage.setItem(IMAGE_SESSION_KEY, JSON.stringify({
        savedAt: Date.now(),
        mode: uploadedFile.value ? mode.value : 'text2img',
        prompt: prompt.value,
        style: style.value,
        resolution: resolution.value,
        steps: steps.value,
        cfgScale: cfgScale.value,
        denoising: denoising.value,
        seed: seed.value,
        isGenerating: isGenerating.value,
        generatedImages: persistableImages(generatedImages.value),
        lastGeneratedImage: lastImage && (lastImage.ref || (typeof lastImage.url === 'string' && !lastImage.url.startsWith('blob:')))
          ? { ref: lastImage.ref || null, url: lastImage.ref ? null : lastImage.url, prompt: lastImage.prompt || '' }
          : null,
        originalPrompt: originalPrompt.value,
      }))
    } catch (err) {
      console.warn('保存绘画会话失败:', err)
    }
  }

  function restoreSession() {
    try {
      const raw = sessionStorage.getItem(IMAGE_SESSION_KEY)
      if (!raw) return null
      const saved = JSON.parse(raw)
      if (!saved || typeof saved !== 'object') return null
      if (saved.savedAt && Date.now() - saved.savedAt > SESSION_TTL_MS) {
        sessionStorage.removeItem(IMAGE_SESSION_KEY)
        return null
      }
      return saved
    } catch {
      return null
    }
  }

  async function restoreImages(savedImages) {
    const images = await Promise.all((savedImages || []).map(async (img) => {
      if (!img) return null
      const reference = img.ref || img.url
      if (!reference) return null
      try {
        return {
          url: await referenceToDisplayUrl(reference),
          ref: img.ref || (isGeneratedResource(reference) ? filenameOf(reference) : null)
        }
      } catch {
        // 单张图片恢复失败不应阻断历史记录加载。
        return null
      }
    }))
    return images.filter(Boolean)
  }

  async function applySession(saved) {
    if (!saved) return false
    // 参考文件无法写入 sessionStorage，图生图会话回退到文生图，避免生成按钮被锁死
    mode.value = 'text2img'
    prompt.value = typeof saved.prompt === 'string' ? saved.prompt : ''
    style.value = saved.style || 'realistic'
    resolution.value = normalizeResolution(saved.resolution)
    steps.value = Number.isFinite(saved.steps) ? saved.steps : 25
    cfgScale.value = Number.isFinite(saved.cfgScale) ? saved.cfgScale : 7.5
    denoising.value = Number.isFinite(saved.denoising) ? saved.denoising : 0.7
    seed.value = Number.isFinite(saved.seed) ? saved.seed : -1
    generatedImages.value = await restoreImages(saved.generatedImages)
    const savedLast = saved.lastGeneratedImage
    const lastReference = savedLast && (savedLast.ref || savedLast.url)
    if (lastReference) {
      try {
        lastGeneratedImage.value = {
          url: await referenceToDisplayUrl(lastReference),
          ref: savedLast.ref || (isGeneratedResource(lastReference) ? filenameOf(lastReference) : null),
          prompt: savedLast.prompt || ''
        }
      } catch {
        lastGeneratedImage.value = null
      }
    } else {
      lastGeneratedImage.value = null
    }
    originalPrompt.value = saved.originalPrompt || ''
    return Boolean(saved.isGenerating && prompt.value.trim() && mode.value === 'text2img')
  }

  function markPageUnloading() {
    pageUnloading = true
    persistSession()
  }

  function onFileSelect(e) {
    const file = e.target.files?.[0]
    if (file) setFile(file)
  }

  function onDrop(e) {
    const file = e.dataTransfer.files?.[0]
    if (file) setFile(file)
  }

  // 冷启动时本地缓存可能为空，先向后端同步一次 Key 列表再判定
  async function ensureImageKey() {
    if (apiKeyStore.hasSiliconflowKey) return true
    await apiKeyStore.ensureKeysLoaded?.()
    return apiKeyStore.hasSiliconflowKey
  }

  async function handleGenerate() {
    if (!canGenerate.value || isGenerating.value) return
    
    // 检查 API Key 配置
    if (!(await ensureImageKey())) {
      error.value = '请先配置 API Key/接口密钥后再使用'
      taskFeedback.fail(error.value, { stage: mode.value === 'img2img' ? '图生图' : '文生图', nextAction: '配置 API Key/接口密钥后重新生成' })
      return
    }

    resolution.value = normalizeResolution(resolution.value)
    const requestResolution = resolution.value
    // 界面上的 -1 表示随机；必须发送真实种子，否则同 prompt 会一直命中后端缓存而不新增历史。
    const requestSeed = seed.value === -1 ? Math.floor(Math.random() * 999999999) : seed.value

    isGenerating.value = true
    error.value = ''
    generatedImages.value = []
    persistSession()
    taskFeedback.start({
      stage: '正在生成图片',
      progress: null
    }, { mode: mode.value })

    abortController = new AbortController()

    try {
      let data
      if (mode.value === 'text2img') {
        const [w, h] = requestResolution.split('x').map(Number)
        data = await api.kolors.textToImage(prompt.value.trim(), {
          style: style.value,
          width: w,
          height: h,
          steps: steps.value,
          cfg_scale: cfgScale.value,
          seed: requestSeed
        }, apiKeyStore.siliconflowKey?.token, abortController.signal)
      } else {
        const formData = new FormData()
        formData.append('image', uploadedFile.value)
        formData.append('prompt', prompt.value.trim())
        formData.append('denoising_strength', denoising.value)
        formData.append('steps', steps.value)
        if (seed.value !== -1) formData.append('seed', seed.value)
        if (requestResolution !== 'keep') {
          const [w, h] = requestResolution.split('x').map(Number)
          formData.append('width', w)
          formData.append('height', h)
        }
        formData.append('seed', requestSeed)
        formData.append('api_key_token', apiKeyStore.siliconflowKey?.token || '')
        data = await api.kolors.imageToImage(formData, {}, null, abortController.signal)
      }

      const references = data?.paths?.length ? data.paths : (data?.images || [])
      if (!references.length) {
        throw new Error('返回数据格式异常')
      }
      // 后端响应即视为任务完成，图片 blob 仍在后台取回，避免完成态被图片加载拖慢。
      taskFeedback.complete({
        stage: '图片生成完成',
        progress: 100,
        nextAction: '下载图片或基于结果继续修改'
      }, { mode: mode.value, images: references })

      const images = await responseToImages(data)
      if (!images.length) {
        throw new Error('返回数据格式异常')
      }
      generatedImages.value = images
      // 保存最后一张图片用于增量修改；ref 用于刷新后重新取回受保护资源
      lastGeneratedImage.value = { url: images[0].url, ref: images[0].ref, prompt: prompt.value.trim() }
      originalPrompt.value = prompt.value.trim()

      persistSession()
      await loadHistory()
    } catch (e) {
      if (e.name === 'AbortError') {
        taskFeedback.update({ status: 'paused', stage: '生成已取消', nextAction: '调整参数后重新生成' })
        return
      }
      error.value = e.message || '生成失败'
      const resolutionIssue = /image_size|分辨率/i.test(error.value)
      taskFeedback.fail(error.value, {
        stage: mode.value === 'img2img' ? '图生图失败' : '文生图失败',
        nextAction: resolutionIssue ? '改用 1024 × 1024 后重试' : '检查输入后重新生成'
      }, { mode: mode.value })
    } finally {
      abortController = null
      isGenerating.value = false
      persistSession()
    }
  }

  function handleTaskFeedbackAction(action) {
    if (action === 'cancel' && abortController) abortController.abort()
    if (action === 'retry') handleSmartGenerate()
    if (action === 'download' && generatedImages.value[0]) downloadImage(generatedImages.value[0])
  }

  function retryWithDefaultResolution() {
    resolution.value = RECOVERY_RESOLUTION
    error.value = ''
    handleGenerate()
  }

  function markCanvasImageFailed(img) {
    img.loadError = true
  }

  async function retryCanvasImage(img) {
    try {
      const url = img.ref
        ? await referenceToDisplayUrl(img.ref, objectUrls)
        : img.url
      if (!url) throw new Error('作品图片不可用')
      img.url = url
      img.loadError = false
      error.value = ''
    } catch (e) {
      error.value = e.message || '作品图片加载失败，请稍后重试'
    }
  }

  function downloadImage(img) {
    const a = document.createElement('a')
    a.href = img.url
    a.download = `ai-image-${Date.now()}.png`
    a.click()
  }

  function useAsReference(img) {
    if (previewUrl.value) {
      URL.revokeObjectURL(previewUrl.value)
    }
    mode.value = 'img2img'
    previewUrl.value = img.url
    // 从 URL 获取 blob 作为文件
    fetch(img.url).then(r => r.blob()).then(blob => {
      uploadedFile.value = new File([blob], 'reference.png', { type: 'image/png' })
    }).catch(() => {
      // fetch 失败时回退到纯文本模式
      error.value = '无法加载参考图片，请重新上传'
      mode.value = 'text2img'
      if (previewUrl.value) {
        URL.revokeObjectURL(previewUrl.value)
        previewUrl.value = ''
      }
    })
  }

  // 智能增量修改：检测 prompt 变化自动使用 img2img
  async function handleSmartGenerate() {
    if (!canGenerate.value || isGenerating.value) return
    
    // 检查 API Key 配置
    if (!(await ensureImageKey())) {
      error.value = '请先配置 API Key/接口密钥后再使用'
      taskFeedback.fail(error.value, { stage: '等待生成配置', nextAction: '配置 API Key/接口密钥后重新生成' })
      return
    }
    
    // 如果有上一张图片，且 prompt 变了，自动使用 img2img
    const shouldUseImg2Img = lastGeneratedImage.value && 
                             mode.value === 'text2img' && 
                             prompt.value.trim() !== originalPrompt.value &&
                             prompt.value.trim() !== ''
    
    if (shouldUseImg2Img) {
      // 自动设置参考图片
      if (previewUrl.value) {
        URL.revokeObjectURL(previewUrl.value)
      }
      previewUrl.value = lastGeneratedImage.value.url
      
      // 从 URL 获取 blob 作为文件
      try {
        const response = await fetch(lastGeneratedImage.value.url)
        const blob = await response.blob()
        uploadedFile.value = new File([blob], 'reference.png', { type: 'image/png' })
      } catch {
        error.value = '无法加载参考图片，请重新上传'
        taskFeedback.fail(error.value, { stage: '加载参考图片失败', nextAction: '重新上传参考图片' })
        return
      }
      
      // 切换到 img2img 模式
      mode.value = 'img2img'
      
      // 使用默认降噪强度 0.7（保留原图结构，允许修改）
      denoising.value = 0.7
    }
    
    // 调用原始生成函数
    await handleGenerate()
  }

  // 清除参考图片，重新开始文生图
  function clearReference() {
    lastGeneratedImage.value = null
    originalPrompt.value = ''
    if (previewUrl.value) {
      URL.revokeObjectURL(previewUrl.value)
      previewUrl.value = ''
    }
    uploadedFile.value = null
    mode.value = 'text2img'
  }

  function createHistoryItem(item, index) {
    const reference = (item.image_urls && item.image_urls[0]) || ''
    const isResource = isGeneratedResource(reference)
    const prompt = typeof item.prompt === 'string' ? item.prompt : ''
    let hue = 210
    for (let i = 0; i < prompt.length; i += 1) {
      hue = (hue * 31 + prompt.charCodeAt(i)) % 360
    }
    return {
      id: item.image_id || item.id,
      url: isResource ? '' : reference,
      ref: isResource ? filenameOf(reference) : null,
      prompt,
      hue,
      failed: !reference,
      loading: Boolean(reference) && isResource,
      priority: index < HISTORY_EAGER_COUNT
    }
  }

  let historyLoadSequence = 0
  let historyDeferredTimer = null

  function cancelHistoryDeferredLoad() {
    if (historyDeferredTimer) {
      window.clearTimeout(historyDeferredTimer)
      historyDeferredTimer = null
    }
  }

  function scheduleDeferredHistoryLoad(items, bucket, sequence) {
    if (!items.length) return
    cancelHistoryDeferredLoad()
    historyDeferredTimer = window.setTimeout(() => {
      historyDeferredTimer = null
      if (sequence !== historyLoadSequence) return
      mapWithConcurrency(
        items,
        HISTORY_RESOURCE_CONCURRENCY,
        item => hydrateHistoryItem(item, bucket)
      )
    }, HISTORY_DEFERRED_DELAY_MS)
  }

  async function hydrateHistoryItem(item, bucket) {
    if (!item.ref) return item
    try {
      const url = await withTimeout(referenceToDisplayUrl(item.ref, bucket))
      if (!url) throw new Error('历史图片不可用')
      item.url = url
      item.failed = false
    } catch {
      item.url = ''
      item.failed = true
    } finally {
      item.loading = false
    }
    return item
  }

  async function loadHistory() {
    const sequence = ++historyLoadSequence
    cancelHistoryDeferredLoad()
    try {
      const data = await api.kolors.getHistory(1, 20)
      if (sequence !== historyLoadSequence) return
      const nextHistoryUrls = new Set()
      releaseUrls(historyObjectUrls)
      historyObjectUrls = nextHistoryUrls
      // 先渲染列表，再后台取缩略图，避免大图 blob 加载拖住整段历史。
      history.value = (data.items || []).map(createHistoryItem)
      const loadingItems = history.value.filter(item => item.loading)
      const eagerItems = loadingItems.slice(0, HISTORY_EAGER_COUNT)
      const deferredItems = loadingItems.slice(HISTORY_EAGER_COUNT)
      // 首屏 8 张优先并行拉取，避免骨架在可见区域停留。
      await mapWithConcurrency(
        eagerItems,
        HISTORY_EAGER_CONCURRENCY,
        item => hydrateHistoryItem(item, nextHistoryUrls)
      )
      if (sequence !== historyLoadSequence) return
      scheduleDeferredHistoryLoad(deferredItems, nextHistoryUrls, sequence)
    } catch (e) {
      if (sequence === historyLoadSequence) {
        error.value = e.message || '加载历史记录失败'
      }
    }
  }

  async function retryHistoryItem(item) {
    if (!item?.ref) return
    item.loading = true
    await hydrateHistoryItem(item, historyObjectUrls)
    if (!item.failed) {
      error.value = ''
    } else {
      error.value = '历史图片加载失败，请稍后重试'
    }
  }

  async function showHistoryItem(item, { silent = false } = {}) {
    if (!item) return
    try {
      let url = item.url
      if (url && historyObjectUrls.has(url)) {
        // 画布继续使用这张图，移交所有权，避免历史刷新时被回收。
        historyObjectUrls.delete(url)
        objectUrls.add(url)
      } else if (!url && item.ref) {
        url = await referenceToDisplayUrl(item.ref, objectUrls)
      }
      if (!url) return
      generatedImages.value = [{ url, ref: item.ref }]
      lastGeneratedImage.value = { url, ref: item.ref, prompt: item.prompt }
      originalPrompt.value = item.prompt
      prompt.value = item.prompt
      error.value = ''
    } catch {
      if (!silent) error.value = '无法加载历史图片，请稍后重试'
    }
  }

  async function deleteHistory(id) {
    try {
      await api.kolors.deleteHistory(id)
      history.value = history.value.filter(h => h.id !== id)
    } catch (e) {
      error.value = e.message || '删除历史记录失败'
    }
  }

  async function clearHistory() {
    try {
      await ElMessageBox.confirm(
        `确定要清空全部 ${history.value.length} 条历史记录吗？此操作不可恢复。`,
        '清空历史',
        { confirmButtonText: '确定清空', cancelButtonText: '取消', type: 'warning' }
      )
    } catch {
      return
    }
    try {
      await api.kolors.clearHistory()
      historyLoadSequence += 1
      cancelHistoryDeferredLoad()
      releaseUrls(historyObjectUrls)
      historyObjectUrls = new Set()
      history.value = []
    } catch (e) {
      error.value = e.message || '清空历史记录失败'
    }
  }

  onMounted(async () => {
    const saved = restoreSession()
    let shouldResume = false
    try {
      shouldResume = await applySession(saved)
    } catch (e) {
      console.warn('恢复绘画会话失败:', e)
    }
    await loadHistory()
    if (!saved && generatedImages.value.length === 0) {
      await showHistoryItem(history.value.find(item => item.url && !item.failed), { silent: true })
    }
    window.addEventListener('beforeunload', markPageUnloading)
    window.addEventListener('pagehide', markPageUnloading)
    if (shouldResume) handleGenerate()
  })

  onUnmounted(() => {
    historyLoadSequence += 1
    cancelHistoryDeferredLoad()
    window.removeEventListener('beforeunload', markPageUnloading)
    window.removeEventListener('pagehide', markPageUnloading)
    releaseUrls(objectUrls)
    releaseUrls(historyObjectUrls)
    if (abortController && !pageUnloading) {
      abortController.abort()
      isGenerating.value = false
    }
    persistSession()
    if (previewUrl.value) {
      URL.revokeObjectURL(previewUrl.value)
    }
  })

  watch(
    [mode, prompt, style, resolution, steps, cfgScale, denoising, seed, isGenerating, generatedImages, lastGeneratedImage, originalPrompt],
    persistSession,
    { deep: true }
  )

  function setFile(file) {
    if (isGenerating.value) return
    if (!['image/jpeg', 'image/png', 'image/webp'].includes(file.type)) {
      error.value = '请选择 JPG、PNG 或 WEBP 图片'
      return
    }
    if (file.size > 10 * 1024 * 1024) {
      error.value = '图片大小不能超过 10MB'
      return
    }
    if (previewUrl.value) {
      URL.revokeObjectURL(previewUrl.value)
    }
    uploadedFile.value = file
    previewUrl.value = URL.createObjectURL(file)
    error.value = ''
  }
</script>

<style scoped>
  .image-generate-page { flex: 1; min-height: 0; display: flex; flex-direction: column; background: var(--surface-app); color: var(--content-primary); }
  .image-generate-page *, .image-generate-page *::before, .image-generate-page *::after { box-sizing: border-box; }
  .header-title h1 { margin: 0; font: inherit; }
  button:focus-visible, summary:focus-visible, input:focus-visible, select:focus-visible, textarea:focus-visible { outline: 2px solid var(--focus-ring-color); outline-offset: 2px; }
  button:disabled { cursor: not-allowed; opacity: 0.5; }
  .selected-file { overflow-wrap: anywhere; color: var(--text-secondary); font-size: 12px; }
  .advanced-options { display: block; }
  .advanced-options summary { padding: 8px 0; cursor: pointer; }
  .advanced-options summary span { margin-left: 8px; font-weight: 400; font-size: 12px; color: var(--text-tertiary); }
  .advanced-options[open] .advanced-group { margin-top: 12px; }
  .result-heading { display: flex; justify-content: space-between; align-items: center; gap: 12px; flex-wrap: wrap; margin-bottom: 24px; }
  .result-heading h2 { margin: 0; font-size: 16px; }
  .result-heading span { color: var(--text-tertiary); font-size: 12px; }
  .page-header {
    display: flex;
    align-items: center;
    justify-content: flex-start;
    gap: 16px;
    min-height: 64px;
    padding: 12px 24px;
    background: var(--surface-app);
    border-bottom: 1px solid var(--border-color);
    flex-wrap: nowrap;
  }

  .back-btn {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 8px 16px;
    background: var(--bg-tertiary);
    border: 1px solid var(--border-color);
    border-radius: var(--radius-control);
    color: var(--text-secondary);
    font-size: 14px;
    cursor: pointer;
  }

  .back-btn:hover { background: var(--hover-bg); color: var(--text-primary); }
  .back-btn svg { width: 16px; height: 16px; }

  .header-title { display: flex; align-items: center; gap: 12px; min-width: 0; }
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
  .title-icon svg { width: 24px; height: 24px; }
  .title-text { display: flex; flex-direction: column; gap: 2px; min-width: 0; }
  .title-text h1 {
    margin: 0;
    color: var(--text-primary);
    font-size: var(--font-h2-size);
    line-height: var(--font-h2-line);
    font-weight: 600;
  }
  .title-text span { color: var(--text-tertiary); font-size: var(--font-small-size); line-height: var(--font-small-line); }
  .header-hint { font-size: var(--font-small-size); color: var(--text-tertiary); white-space: nowrap; }
  .header-actions { margin-left: auto; }

  .page-content {
    flex: 1;
    display: grid;
    grid-template-columns: minmax(300px, 420px) minmax(0, 1fr);
    min-height: 0;
    gap: 0;
    overflow: hidden;
  }

  .config-panel {
    min-width: 0;
    background: var(--bg-secondary);
    border-right: 1px solid var(--border-color);
    padding: 24px;
    overflow: hidden;
    display: flex;
    flex-direction: column;
    gap: 16px;
  }

  .config-scroll {
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    display: flex;
    flex-direction: column;
    gap: 24px;
  }

  .config-footer {
    flex-shrink: 0;
    display: flex;
    flex-direction: column;
    gap: 12px;
    padding-top: 12px;
    border-top: 1px solid var(--border-color);
    background: var(--bg-secondary);
  }

  .mode-tabs { display: flex; gap: 8px; }

  .mode-tab {
    flex: 1;
    padding: 10px;
    border: 1px solid var(--border-color);
    border-radius: var(--radius-control);
    background: transparent;
    color: var(--text-secondary);
    font-size: 14px;
    cursor: pointer;
  }

  .mode-tab:hover { background: var(--hover-bg); }
  .mode-tab.active { background: var(--primary-100); border-color: var(--accent-primary); color: var(--accent-primary); }

  .form-section { display: flex; flex-direction: column; gap: 12px; }

  .form-label { font-size: 13px; font-weight: 600; color: var(--text-secondary); }
  .required { color: var(--color-danger-500); }

  .form-textarea {
    width: 100%;
    padding: 12px;
    background: var(--bg-tertiary);
    border: 1px solid var(--border-color);
    border-radius: var(--radius-control);
    color: var(--text-primary);
    font-size: 14px;
    font-family: inherit;
    line-height: 1.7;
    resize: vertical;
  }

  .form-textarea:focus { outline: none; border-color: var(--accent-primary); }
  .form-textarea:disabled { opacity: 0.5; }

  .char-count { font-size: 12px; color: var(--text-tertiary); text-align: right; }
  .char-count.over, .prompt-hint.over { color: var(--color-danger-500); }
  .prompt-hint { margin: 6px 0 0; font-size: 12px; line-height: 1.5; color: var(--text-tertiary); }

  .upload-area {
    border: 2px dashed var(--border-color);
    border-radius: var(--radius-card);
    padding: 24px;
    text-align: center;
    cursor: pointer;
    transition: border-color var(--motion-fast), background var(--motion-fast);
  }

  .upload-area:hover { border-color: var(--accent-primary); background: var(--primary-50); }

  .upload-preview { max-width: 100%; max-height: 200px; border-radius: var(--radius-control); }

  .upload-placeholder { display: flex; flex-direction: column; align-items: center; gap: 8px; color: var(--text-tertiary); }
  .upload-placeholder svg { width: 40px; height: 40px; opacity: 0.5; }
  .upload-hint { font-size: 12px; }

  .file-input { position: absolute; width: 1px; height: 1px; padding: 0; overflow: hidden; clip-path: inset(50%); }
  .upload-area:focus-within { outline: 2px solid var(--focus-ring-color); outline-offset: 2px; }

  .style-grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 8px; }

  .style-card {
    display: flex;
    flex-direction: column;
    gap: 2px;
    min-width: 0;
    background: transparent;
    font-family: inherit;
    padding: 8px;
    border: 1px solid var(--border-color);
    border-radius: var(--radius-control);
    cursor: pointer;
    transition: border-color var(--motion-fast), background var(--motion-fast);
  }

  .style-card:hover { background: var(--hover-bg); }
  .style-card.selected {
    border-color: var(--accent-primary);
    background: var(--primary-100);
  }

  .style-preview {
    position: relative;
    display: flex;
    align-items: center;
    justify-content: center;
    aspect-ratio: 4 / 3;
    border-radius: var(--radius-control);
    margin-bottom: 8px;
    overflow: hidden;
  }
  .style-preview img { width: 100%; height: 100%; object-fit: cover; display: block; }
  .style-selected-mark {
    position: absolute;
    top: 5px;
    right: 5px;
    z-index: 2;
    display: flex;
    align-items: center;
    justify-content: center;
    width: 18px;
    height: 18px;
    border-radius: 50%;
    background: #ffffff;
    color: var(--primary-600);
  }
  .style-selected-mark svg { width: 11px; height: 11px; }
  .style-name { color: var(--text-primary); font-size: var(--font-body-size); line-height: 20px; font-weight: 600; }
  .style-desc { color: var(--text-tertiary); font-size: var(--font-caption-size); line-height: var(--font-caption-line); }

  .form-select {
    width: 100%;
    padding: 10px;
    background: var(--bg-tertiary);
    border: 1px solid var(--border-color);
    border-radius: var(--radius-control);
    color: var(--text-primary);
    font-size: 14px;
  }

  .form-select:focus { outline: none; border-color: var(--accent-primary); }

  .advanced-group {
    display: flex;
    flex-direction: column;
    gap: 16px;
    padding: 12px;
    background: var(--bg-tertiary);
    border-radius: var(--radius-control);
  }

  .slider-item { display: flex; flex-direction: column; gap: 8px; }

  .slider-header { display: flex; justify-content: space-between; align-items: center; font-size: 13px; color: var(--text-secondary); }
  .slider-value { font-weight: 600; color: var(--text-primary); }

  .slider-item input[type="range"] {
    width: 100%;
    accent-color: var(--accent-primary);
  }

  .btn-random {
    width: 24px;
    height: 24px;
    border: none;
    border-radius: var(--radius-control);
    background: var(--hover-bg);
    color: var(--text-secondary);
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .btn-random:hover { background: var(--bg-tertiary); }

  .seed-input {
    width: 100%;
    padding: 8px;
    background: var(--bg-tertiary);
    border: 1px solid var(--border-color);
    border-radius: var(--radius-control);
    color: var(--text-primary);
    font-size: 13px;
  }

  .btn-generate {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 8px;
    padding: 14px;
    background: var(--gradient-primary);
    border: none;
    border-radius: var(--radius-control);
    color: white;
    font-size: 16px;
    font-weight: 600;
    cursor: pointer;
  }

  .btn-generate:hover:not(:disabled) { background: color-mix(in srgb, var(--accent-primary) 88%, #000); }
  .btn-generate:disabled { opacity: 0.5; cursor: not-allowed; }

  .loading-spinner { width: 20px; height: 20px; }

  .result-error {
    display: flex;
    align-items: center;
    justify-content: space-between;
    flex-wrap: wrap;
    gap: 8px;
    padding: 12px;
    margin-bottom: 16px;
    background: var(--color-danger-50);
    border: 1px solid rgba(239, 68, 68, 0.25);
    border-radius: var(--radius-control);
    color: var(--color-danger-500);
    font-size: 13px;
  }

  .btn-resolution-recovery,
  .btn-inline-retry,
  .btn-retry {
    border: 1px solid currentColor;
    border-radius: var(--radius-control);
    background: transparent;
    color: inherit;
    font-size: 12px;
    padding: 5px 10px;
    cursor: pointer;
  }

  .btn-resolution-recovery:hover,
  .btn-inline-retry:hover,
  .btn-retry:hover { background: rgba(255, 255, 255, 0.45); }

  .result-panel {
    min-width: 0;
    padding: 24px;
    overflow-y: auto;
    display: flex;
    flex-direction: column;
  }

  .empty-state, .loading-state {
    min-height: 260px;
    text-align: center;
    padding: 24px;
    line-height: 1.7;
    flex: 1;
    display: flex;
    flex-direction: column;
    align-items: center;
    justify-content: center;
    gap: 16px;
    color: var(--text-tertiary);
  }

  .empty-state svg, .loading-state svg { width: 64px; height: 64px; opacity: 0.3; }
  .empty-state h3 { font-size: 20px; color: var(--text-secondary); }

  .loading-dots { display: flex; gap: 8px; }
  .loading-dots span {
    width: 10px;
    height: 10px;
    border-radius: 50%;
    background: var(--accent-primary);
    animation: loading 1.4s infinite;
  }

  .loading-dots span:nth-child(2) { animation-delay: 0.2s; }
  .loading-dots span:nth-child(3) { animation-delay: 0.4s; }

  @keyframes loading {
    0%, 80%, 100% { opacity: 0.3; transform: scale(0.8); }
    40% { opacity: 1; transform: scale(1); }
  }

  .images-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(280px, 100%), 1fr)); gap: 16px; }

  .image-card {
    border-radius: var(--radius-card);
    overflow: hidden;
    background: var(--bg-secondary);
    position: relative;
    box-shadow: var(--shadow-sm);
  }

  .image-card:hover .image-actions, .image-card:focus-within .image-actions { opacity: 1; }

  .generated-image { width: 100%; display: block; }

  .image-load-error,
  .history-load-error {
    min-height: 160px;
    display: flex;
    flex-direction: column;
    align-items: center;
    justify-content: center;
    gap: 10px;
    padding: 16px;
    color: var(--text-tertiary);
    font-size: 13px;
    text-align: center;
  }

  .history-load-error svg {
    width: 24px;
    height: 24px;
    color: var(--text-tertiary);
  }

  .history-retry {
    min-height: 28px;
    padding: 0;
    border: none;
    background: transparent;
    color: var(--text-secondary);
    font-size: 12px;
    cursor: pointer;
    text-decoration: underline;
    text-underline-offset: 3px;
  }

  .image-actions {
    display: flex;
    gap: 8px;
    padding: 12px;
    background: #182329;
    opacity: 1;
    transition: opacity var(--motion-fast);
  }

  .btn-icon {
    width: 44px;
    height: 44px;
    border: none;
    border-radius: var(--radius-control);
    background: rgba(255, 255, 255, 0.15);
    color: white;
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .btn-icon:hover { background: rgba(255, 255, 255, 0.25); }
  .btn-icon svg { width: 18px; height: 18px; }

  .history-section { margin-top: 32px; }

  .history-header { display: flex; justify-content: space-between; align-items: center; margin-bottom: 16px; }
  .history-actions { display: flex; align-items: center; gap: 8px; }
  .history-header h4 { margin: 0; font-size: 15px; color: var(--text-secondary); }

  .btn-clear {
    padding: 6px 12px;
    border: 1px solid rgba(239, 68, 68, 0.3);
    border-radius: var(--radius-control);
    background: transparent;
    color: var(--color-danger-500);
    font-size: 12px;
    cursor: pointer;
  }

  .btn-clear:hover { background: var(--color-danger-50); }

  .history-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(120px, 1fr)); gap: 8px; }

  .history-item {
    position: relative;
    border-radius: var(--radius-control);
    overflow: hidden;
    aspect-ratio: 1;
  }

  .history-load-error {
    width: 100%;
    height: 100%;
    min-height: 0;
    background: var(--bg-secondary);
  }

  .history-loading {
    position: relative;
    width: 100%;
    height: 100%;
    display: flex;
    align-items: center;
    justify-content: center;
    background:
      linear-gradient(
        135deg,
        hsl(var(--history-hue, 210) 58% 62% / 0.32),
        hsl(calc(var(--history-hue, 210) + 48) 52% 74% / 0.18)
      ),
      var(--bg-secondary);
  }

  .history-skeleton {
    width: 100%;
    height: 100%;
    background: linear-gradient(
      100deg,
      transparent 30%,
      color-mix(in srgb, var(--bg-primary) 38%, transparent) 50%,
      transparent 70%
    );
    background-size: 220% 100%;
    animation: historySkeleton 1.5s ease-in-out infinite;
  }

  @keyframes historySkeleton {
    from { background-position: 180% 0; }
    to { background-position: -40% 0; }
  }

  .history-preview {
    display: block;
    width: 100%;
    height: 100%;
    padding: 0;
    border: none;
    background: none;
    cursor: pointer;
  }

  .history-item img {
    width: 100%;
    height: 100%;
    object-fit: cover;
    animation: historyFade 200ms ease-out;
  }

  @keyframes historyFade {
    from { opacity: 0; }
    to { opacity: 1; }
  }

  .history-overlay {
    position: absolute;
    inset: 0;
    display: flex;
    align-items: flex-start;
    justify-content: flex-end;
    padding: 6px;
    background: rgba(0, 0, 0, 0.5);
    opacity: 0;
    transition: opacity 150ms;
    pointer-events: none;
  }

  .history-item:hover .history-overlay, .history-item:focus-within .history-overlay { opacity: 1; }

  .history-overlay .btn-icon-sm { pointer-events: auto; }

  .btn-icon-sm {
    width: 32px;
    height: 32px;
    border: none;
    border-radius: var(--radius-control);
    background: rgba(239, 68, 68, 0.8);
    color: white;
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .btn-icon-sm svg { width: 16px; height: 16px; }

  .incremental-hint {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 10px 12px;
    background: linear-gradient(135deg, rgba(20, 184, 166, 0.1), rgba(59, 130, 246, 0.1));
    border: 1px solid rgba(20, 184, 166, 0.3);
    border-radius: var(--radius-control);
    font-size: 13px;
    color: var(--text-secondary);
  }

  .incremental-hint svg {
    width: 16px;
    height: 16px;
    flex-shrink: 0;
    color: var(--accent-primary);
  }

  .btn-clear-reference {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 8px;
    width: 100%;
    padding: 10px;
    background: transparent;
    border: 1px solid var(--border-color);
    border-radius: var(--radius-control);
    color: var(--text-tertiary);
    font-size: 13px;
    cursor: pointer;
    transition: border-color var(--motion-fast), background var(--motion-fast), color var(--motion-fast);
  }

  .btn-clear-reference:hover {
    background: var(--hover-bg);
    color: var(--text-secondary);
    border-color: var(--text-secondary);
  }

  .btn-clear-reference svg {
    width: 14px;
    height: 14px;
  }
  @media (hover: none) {
    .history-overlay { opacity: 1; inset: auto 0 0 auto; padding: 6px; border-radius: var(--radius-control) 0 0 0; }
  }
  @media (max-width: 800px) {
    .image-generate-page { overflow-y: auto; }
    .page-header { padding: 14px 16px; flex-wrap: wrap; gap: 12px; }
    .header-actions { display: none; }
    .page-content { display: flex; flex-direction: column; overflow: visible; flex: none; }
    .config-panel { padding: 20px 16px; border-right: 0; border-bottom: 1px solid var(--border-color); overflow: visible; gap: 20px; }
    .config-scroll { overflow: visible; min-height: auto; }
    .result-panel { padding: 24px 16px; overflow: visible; }
  }
  @media (max-width: 480px) {
    .page-header { flex-wrap: nowrap; }
    .title-text span { display: none; }
  }
  @media (prefers-reduced-motion: reduce) {
    .loading-dots span { animation: none; }
  }
</style>
