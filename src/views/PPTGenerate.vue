<template>
  <div class="ppt-generate-page">
    <header class="page-header">
      <button class="back-btn" type="button" aria-label="返回首页" @click="goBack">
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
          <span class="title-name">AI PPT 生成</span>
          <span class="title-sub">输入主题，生成大纲与可下载演示稿</span>
        </span>
      </div>
      <div class="header-actions">
         <button class="header-btn" type="button" title="生成历史" :aria-expanded="showHistoryPanel" aria-controls="ppt-history-panel" @click="toggleHistory">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="18" height="18">
            <circle cx="12" cy="12" r="10"/><polyline points="12 6 12 12 16 14"/>
          </svg>
          历史
        </button>
      </div>
    </header>

    <div class="page-content">
      <aside class="config-panel">
        <div class="config-scroll">
        <div class="form-group">
          <label>主题 / 描述 <span class="required">*</span></label>
          <textarea
            v-model="topic"
            placeholder="请输入 PPT 主题，例如：帮我做一个关于 2026 年人工智能发展趋势的技术汇报"
            rows="4"
            :disabled="generating"
            :aria-invalid="topicOverLimit > 0"
            :aria-describedby="topicOverLimit > 0 ? 'ppt-topic-count ppt-topic-warning' : 'ppt-topic-count'"
          ></textarea>
          <div
            id="ppt-topic-count"
            class="char-count"
            :class="{ 'is-over-limit': topicOverLimit > 0 }"
            :aria-live="topicOverLimit > 0 ? 'polite' : 'off'"
          >
            {{ topic.length }} / 2000
            <span v-if="topicOverLimit > 0">· 超出 {{ topicOverLimit }} 字</span>
          </div>
          <p v-if="topicOverLimit > 0" id="ppt-topic-warning" class="char-warning" role="alert">
            主题最多 2000 字，请精简 {{ topicOverLimit }} 字后再生成
          </p>
        </div>

        <!-- 文件上传区域 -->
        <div class="form-group">
          <label>上传文件生成 <span class="optional">（可选）</span></label>
          <div
            class="file-upload-area"
            :class="{ 'has-file': uploadedFile }"
            @dragover.prevent
            @drop.prevent="handleFileDrop"
          >
            <div v-if="!uploadedFile" class="upload-placeholder" @click="triggerFileInput">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" width="32" height="32">
                <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/>
                <polyline points="17 8 12 3 7 8"/>
                <line x1="12" y1="3" x2="12" y2="15"/>
              </svg>
              <p>拖拽文件到此处，或点击上传</p>
              <span class="upload-hint">支持 PDF、Word、TXT、Markdown 与代码</span>

            </div>
            <div v-else class="file-info">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" width="24" height="24">
                <path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/>
                <polyline points="14 2 14 8 20 8"/>
              </svg>
              <div class="file-details">
                <span class="file-name">{{ uploadedFile.name }}</span>
                <span class="file-size">{{ formatFileSize(uploadedFile.size) }}</span>
              </div>
              <button class="remove-file" title="移除文件" @click.stop="removeFile">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="16" height="16">
                  <line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/>
                </svg>
              </button>
            </div>
          </div>
          <p v-if="uploadedFile" class="upload-hint file-mode-hint">将根据上传文件生成大纲，可先审阅再生成</p>
          <input ref="fileInputRef" type="file" accept=".txt,.md,.pdf,.docx,.doc,.py,.js,.ts,.json,.yaml,.yml,.csv,.log" style="display:none" @change="handleFileSelect" />
        </div>

        <div class="form-group">
          <label>选择模板</label>
          <template v-if="workflowStep === 1">
            <button type="button" class="template-card template-auto" :class="{ selected: selectedTemplate === 'auto' }"
              :disabled="outlineSaving" :aria-pressed="selectedTemplate === 'auto'" @click="selectedTemplate = 'auto'">
              自动推荐 · 根据主题与场景选择
            </button>
            <p class="template-hint">选择一种风格，或交给系统按主题推荐。</p>
            <div class="template-grid">
              <button
                v-for="tpl in templates"
                :key="tpl.id"
                type="button"
                class="template-card"
                :disabled="outlineSaving"
                :aria-pressed="selectedTemplate === tpl.id"
                :class="{ selected: selectedTemplate === tpl.id }"
                @click="selectedTemplate = tpl.id"
                :title="tpl.description"
              >
                <div class="template-preview" :style="{ background: tpl.color }">
                  <img v-if="tpl.sample?.status === 'available'" :src="tpl.sample.slides[0]" :alt="`${tpl.name} 封面样张`" loading="lazy">
                  <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
                    <rect x="3" y="3" width="18" height="18" rx="2"/>
                    <line x1="8" y1="8" x2="16" y2="8"/>
                    <line x1="8" y1="12" x2="16" y2="12"/>
                    <line x1="8" y1="16" x2="12" y2="16"/>
                  </svg>
                </div>
                <div class="template-copy">
                  <div class="template-name">{{ tpl.name }}</div>
                  <p class="template-description">{{ tpl.description || '模板描述暂缺' }}</p>
                  <p v-if="tpl.scenarios?.length" class="template-description template-scene">场景：{{ tpl.scenarios.map(scenarioLabel).join('、') }}</p>
                </div>
              </button>
            </div>
            <p v-if="templateListError" class="template-hint" role="status">模板注册表暂不可用，当前显示备用配色。
              <button type="button" @click="loadTemplates">重新加载模板</button>
            </p>
          </template>
          <div v-if="outlineDraft?.template_id" class="template-result" role="status">
            <strong>{{ automaticSelection ? '自动选择结果' : '已采用模板' }}：{{ templateName(outlineDraft.template_id) }}</strong>
            <p v-if="templateRecommendation">场景：{{ scenarioLabel(templateRecommendation.scenario) }}；推荐模板：{{ templateRecommendation.templates.map(templateName).join('、') }}</p>
            <p v-else-if="recommendationLoading">正在加载场景推荐...</p>
            <p v-else>推荐信息暂不可用，已采用模板保持有效。<button type="button" @click="loadRecommendation">重试推荐</button></p>
          </div>
        </div>

        <div class="form-group">
          <label>高级选项</label>
          <div class="advanced-options">
            <div class="option-item">
              <label class="option-label">
                <span>页数</span>
                <select v-model="slideCount" class="option-select">
                  <option value="auto">自动（按主题决定）</option>
                  <option value="8">约 8 页</option>
                  <option value="12">约 12 页</option>
                  <option value="16">约 16 页</option>
                  <option value="20">约 20 页</option>
                </select>
              </label>
              <p class="option-hint">自动模式下会识别主题里写明的页数（如「4 页」）；也可在此直接选择。生成时按该页数创建大纲（含封面），若在大纲阶段手动增删页面，以最终大纲为准。</p>
            </div>
            <div class="option-item">
              <label class="option-label">
                <span>输出格式</span>
                <select v-model="outputFormat" class="option-select">
                  <option value="pptx">PPTX（幻灯片文件）</option>
                  <option value="html">HTML（在线预览）</option>
                  <option value="markdown">Markdown（文档）</option>
                </select>
              </label>
            </div>
            <div class="option-item">
              <label class="option-label">
                <input v-model="autoImages" type="checkbox" class="option-checkbox" />
                <span>自动配图（PPTX 成品）</span>
              </label>
            </div>
            <div class="option-item">
              <label class="option-label">
                <input v-model="enableAnimation" type="checkbox" class="option-checkbox" />
                <span>页面切换动画（PPTX 播放时生效）</span>
              </label>
            </div>
          </div>
        </div>

        </div>
        <div class="config-footer">
        <p v-if="outlineDrafting" class="outline-inline-status" role="status">
          <span>{{ outlineStages[outlineStageIndex] }}</span>
          <span>已用时 {{ formattedOutlineElapsed }}</span>
        </p>
        <button
          v-if="!generating && workflowStep === 1"
          class="generate-btn"
          :disabled="outlineSaving || !canGenerate"
          @click="handleGenerate"
        >
          {{ outlineSaving ? '正在生成大纲...' : uploadedFile ? '根据文件生成 PPT' : '一键生成 PPT' }}
        </button>
        <button
          v-else-if="generating"
          class="generate-btn cancel-btn"
          @click="handleCancel"
        >
          <span class="loading-spinner"></span>
          取消生成
        </button>

        <div v-else-if="workflowStep >= 2 && !generatedFileUrl" class="quality-mode-panel">
          <div class="workflow-heading"><span>质量模式</span></div>
          <label v-for="mode in qualityModes" :key="mode.id" class="quality-mode-option">
            <input v-model="qualityMode" type="radio" :value="mode.id" />
            <span><strong>{{ mode.name }}</strong><small>{{ mode.description }}</small></span>
          </label>
          <p class="quality-mode-hint">选择后，在大纲面板点击「批准并开始生成」。</p>
        </div>

        <TaskFeedbackPanel
          :feedback="taskFeedbackDisplay"
          :connection-status="taskFeedbackConnection"
          :visible="hasTaskFeedback"
          :actions="taskFeedbackActions"
          @action="handleTaskFeedbackAction"
        />
        </div>
      </aside>

      <main class="preview-panel">
        <div v-if="outlineDrafting" class="outline-drafting" role="status">
          <div class="spinner-ring"></div>
          <h3>正在生成大纲</h3>
          <p>{{ outlineStages[outlineStageIndex] }}</p>
          <div class="progress-bar indeterminate" aria-hidden="true">
            <div class="progress-fill"></div>
          </div>
          <p class="progress-elapsed" role="timer">
            已用时 {{ formattedOutlineElapsed }}，{{ uploadedFile ? '文件模式通常需要 1-3 分钟' : '通常需要 30-90 秒' }}
          </p>
          <p v-if="outlineStatusHint" class="progress-hint">{{ outlineStatusHint }}</p>
          <button class="outline-cancel-drafting" type="button" @click="cancelOutlineDrafting">取消大纲生成</button>
          <ol class="stage-list">
            <li v-for="(stage, index) in outlineStages" :key="stage" :class="{ done: index < outlineStageIndex, current: index === outlineStageIndex }">
              {{ stage }}
            </li>
          </ol>
          <ol v-if="outlineSlides.length" class="generation-slide-list">
            <li v-for="(slide, index) in outlineSlides" :key="slide.id || index" class="done">
              <span>{{ index + 1 }}</span>
              <strong>{{ slide.title || `第 ${index + 1} 页` }}</strong>
            </li>
          </ol>
        </div>

        <div v-else-if="workflowStep >= 2 && !generating && !generatedFileUrl" class="outline-review-panel">
          <div class="workflow-heading">
            <span>第 2 步：审阅大纲并开始生成</span>
            <div class="workflow-heading-actions">
              <span class="outline-total">总页数 {{ outlineSlides.length + 1 }}（含封面）</span>
              <span class="workflow-version">v{{ outlineDraft?.version || 1 }}</span>
              <button class="outline-add-btn" type="button" :disabled="outlineSlides.length >= 49" @click="addOutlineSlide">新增页面</button>
            </div>
          </div>
          <p v-if="slideCountNotice" class="outline-count-notice" role="status">{{ slideCountNotice }}</p>
          <div class="outline-board">
            <div v-for="(slide, index) in outlineSlides" :key="slide.id" class="outline-slide-editor">
              <span class="outline-index">{{ index + 1 }}</span>
              <div class="outline-fields">
                <select v-model="slide.slide_type" class="outline-type-select" aria-label="页面类型">
                  <option value="key_points">要点页</option>
                  <option value="data">数据图表</option>
                  <option value="comparison">对比页</option>
                  <option value="timeline">时间线</option>
                  <option value="process">流程页</option>
                  <option value="image_text">图文页</option>
                  <option value="summary">总结页</option>
                  <option value="closing">结论页</option>
                </select>
                <input v-model="slide.title" class="outline-title-input" placeholder="页面标题" />
                <input v-model="slide.key_message" class="outline-message-input" placeholder="页面核心结论" />
                <textarea
                  v-for="(block, blockIndex) in slide.content_blocks"
                  :key="`${slide.id}-block-${blockIndex}`"
                  v-model="block.content"
                  class="outline-content-input"
                  rows="3"
                  :placeholder="`要点 ${blockIndex + 1}`"
                ></textarea>
                <button
                  class="outline-add-block"
                  type="button"
                  :disabled="slide.content_blocks.length >= 6"
                  @click="addContentBlock(slide)"
                >
                  增加要点
                </button>
                <div v-if="slideValidationMessages(slide).length" class="outline-validation">
                  {{ slideValidationMessages(slide).join('；') }}
                </div>
              </div>
              <div class="outline-slide-actions">
                <button class="outline-move-up" type="button" :disabled="index === 0" :aria-label="`上移第 ${index + 1} 页`" @click="moveOutlineSlide(index, -1)">上移</button>
                <button class="outline-move-down" type="button" :disabled="index === outlineSlides.length - 1" :aria-label="`下移第 ${index + 1} 页`" @click="moveOutlineSlide(index, 1)">下移</button>
                <button class="outline-remove" type="button" :disabled="outlineSlides.length === 1" :aria-label="`删除第 ${index + 1} 页`" @click="removeOutlineSlide(index)">删除</button>
              </div>
            </div>
          </div>
          <div class="outline-review-actions">
            <button v-if="workflowStep === 2" class="generate-btn outline-approve-btn" :disabled="outlineSaving || !outlineCanApprove" @click="approveOutline">
              {{ outlineSaving ? '正在保存...' : '批准并开始生成' }}
            </button>
          </div>
        </div>

        <div v-else-if="!generatedSlides.length && !generating && !generatedFileUrl" class="preview-placeholder">
          <div class="preview-placeholder-card">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
              <rect x="2" y="3" width="20" height="14" rx="2"/><line x1="8" y1="21" x2="16" y2="21"/><line x1="12" y1="17" x2="12" y2="21"/>
            </svg>
            <h3>从大纲到成片</h3>
            <p>{{ uploadedFile ? '将根据上传文件生成大纲，可先审阅再生成' : '输入主题后，系统会生成大纲、排版和配图' }}</p>
            <ol class="preview-steps">
              <li><span>1</span>输入主题</li>
              <li><span>2</span>审阅大纲</li>
              <li><span>3</span>生成并下载</li>
            </ol>
          </div>
        </div>

        <div v-else-if="generating && !generatedFileUrl" class="generation-live">
          <div class="progress-section">
            <div class="progress-header">
              <span class="progress-title">正在生成 PPT</span>
              <span class="progress-percentage">{{ generationPercent === null ? '生成中' : `${generationPercent}%` }}</span>
            </div>
            <div class="progress-bar" :class="{ indeterminate: generationPercent === null }">
              <div class="progress-fill" :style="generationPercent === null ? {} : { width: generationPercent + '%' }"></div>
            </div>
            <p class="progress-step">{{ generationStage }}</p>
            <p class="progress-message">{{ progressState?.message || '正在生成，通常需要 1-3 分钟' }}</p>
            <p class="progress-elapsed" role="timer">已用时 {{ formattedElapsed }}</p>
          </div>
          <ol class="generation-slide-list">
            <li
              v-for="(slide, index) in outlineSlides"
              :key="slide.id"
              :class="{ current: currentRenderingIndex === index, done: currentRenderingIndex > index }"
            >
              <span>{{ index + 1 }}</span>
              <strong>{{ slide.title || `第 ${index + 1} 页` }}</strong>
            </li>
          </ol>
        </div>

        <div v-else-if="generatedFileUrl" class="success-container">
          <h3>生成成功！</h3>
          <p v-if="generationSource === 'approved_outline'" class="generation-source-note">
            本次按已批准的大纲渲染页面，大纲由 AI 生成并已人工确认，因此出片很快。
          </p>
          <div class="success-actions">
            <button class="download-link" @click="downloadPpt">
              下载 PPTX 文件
            </button>
            <button v-if="currentTaskId" class="download-link pdf-link" @click="downloadPdf">
              下载 PDF
            </button>
            <button class="preview-btn" @click="goToPreview">
              在线预览
            </button>
            <button class="modify-btn" @click="goToPreview('edit')">
              修改 PPT
            </button>
          </div>
        </div>

        <div v-else-if="generatedSlides.length" class="slides-preview">
          <div v-for="(slide, index) in generatedSlides" :key="index" class="slide-card">
            <div class="slide-header">
              <span class="slide-number">第 {{ index + 2 }} 页</span>
              <span class="slide-type">{{ slideTypeLabel(slide.type || slide.slide_type) }}</span>
            </div>
            <h3>{{ slide.title }}</h3>
            <ul v-if="slide.bullets && slide.bullets.length">
              <li v-for="bullet in slide.bullets" :key="bullet">{{ bullet }}</li>
            </ul>
            <p v-else>{{ slide.content }}</p>
          </div>
        </div>
      </main>
    </div>

    <!-- 历史记录面板 -->
    <div v-if="showHistoryPanel" class="history-panel-overlay" @click.self="showHistoryPanel = false">
          <div id="ppt-history-panel" class="history-panel" role="dialog" aria-modal="true" aria-label="生成历史">
        <div class="history-panel-header">
          <div class="history-heading">
            <h3>生成历史</h3>
            <span class="history-count">
              {{ historyList.length }} / {{ historyTotal }} 条
            </span>
          </div>
          <div class="history-header-actions">
            <button
              type="button"
              class="history-refresh-btn"
              :disabled="loadingHistory || loadingMoreHistory"
              aria-label="刷新 PPT 生成历史"
              @click="loadHistory"
            >
              {{ loadingHistory ? '刷新中...' : '刷新' }}
            </button>
            <button
              type="button"
              class="close-btn"
              title="关闭生成历史"
              aria-label="关闭生成历史"
              @click="showHistoryPanel = false"
            >
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="20" height="20">
                <line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/>
              </svg>
            </button>
          </div>
        </div>
        <div v-if="undoDelete" class="history-undo-bar" role="status">
          <span>已删除《{{ undoDelete.title }}》</span>
          <button type="button" @click="undoDeletedHistory">撤销</button>
        </div>
        <div class="history-panel-body">
          <div v-if="loadingHistory" class="history-loading">加载中...</div>
          <div v-else-if="historyError" class="history-empty" role="alert">
            <p>{{ historyError }}</p>
            <button type="button" class="history-action-btn" @click="loadHistory">重新加载</button>
          </div>
          <div v-else-if="historyList.length === 0" class="history-empty">暂无历史记录</div>
          <div v-else class="history-list">
            <div v-for="item in historyList" :key="item.task_id" class="history-card">
              <div class="history-card-header">
                <span class="history-card-title">{{ historyTitle(item) }}</span>
                <span class="history-card-time">{{ historyTime(item) }}</span>
              </div>
              <div class="history-card-meta">
                <span>{{ historySlideCount(item) }} 页</span>
                <span>{{ item.has_file === false ? '无成品文件' : '可预览' }}</span>
              </div>
              <div class="history-card-actions">
                <button class="history-action-btn history-preview-btn" type="button" :disabled="item.has_file === false" @click="previewHistory(item)">预览</button>
                <button class="history-action-btn history-load-btn" type="button" :disabled="loadingHistoryId === item.task_id" @click="loadFromHistory(item)">{{ loadingHistoryId === item.task_id ? '加载中...' : historyActionLabel(item) }}</button>
                <button class="history-action-btn" type="button" :disabled="item.has_file === false" @click="downloadHistory(item.task_id)">下载</button>
                <button class="history-action-btn delete" type="button" @click="deleteHistory(item)">删除</button>
              </div>
            </div>
            <div v-if="historyHasMore || historyLoadMoreError" class="history-load-more">
              <p v-if="historyLoadMoreError" class="history-more-error" role="alert">
                {{ historyLoadMoreError }}
              </p>
              <button
                type="button"
                class="history-action-btn history-load-more-btn"
                :disabled="loadingMoreHistory"
                @click="loadMoreHistory"
              >
                {{ loadingMoreHistory ? '加载中...' : historyLoadMoreError ? '重试加载' : '加载更多' }}
              </button>
              <span v-if="historyHasMore">还有 {{ historyRemaining }} 条</span>
            </div>
            <p v-else class="history-list-end">已显示全部 {{ historyTotal }} 条</p>
          </div>
        </div>
      </div>
    </div>
  </div>
</template>

<script setup>
import { ref, computed, onMounted, onUnmounted, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { useApiKeyStore } from '@/stores/apikey'
import { api } from '@/utils/api/index'
import { ElMessage, ElMessageBox } from 'element-plus'
import { useTokenManager } from '@/utils/tokenManager'
import { useTaskFeedback } from '@/composables/useTaskFeedback'
import TaskFeedbackPanel from '@/components/TaskFeedbackPanel.vue'

const router = useRouter()
const route = useRoute()
const apiKeyStore = useApiKeyStore()
const { getToken } = useTokenManager()

const topic = ref('')
const selectedTemplate = ref('modern')
const automaticSelection = ref(false)
const templateRecommendation = ref(null)
const recommendationLoading = ref(false)
const recommendationTopic = ref('')
const templateListError = ref(false)
const scenarioNames = { business: '商务汇报', data_report: '数据报告', product_pitch: '产品路演', academic: '学术研究', education: '教育培训', general: '通用' }
const scenarioLabel = scenario => scenarioNames[scenario] || scenario
const templateName = id => templates.value.find(template => template.id === id)?.name || id
const slideCount = ref('auto')
const outputFormat = ref('pptx')
const autoImages = ref(true)
const enableAnimation = ref(true)
const workflowStep = ref(1)
const outlineDraft = ref(null)
const outlineSlides = ref([])
const outlineSaving = ref(false)
const outlineDrafting = ref(false)
const qualityMode = ref('standard')
const qualityModes = [
  { id: 'standard', name: '标准模式', description: '规则质检和自动重排，速度更快' },
  { id: 'refined', name: '精修模式', description: '增加逐页视觉复审，适合正式交付' },
]
const generating = ref(false)
const generatedSlides = ref([])
const generatedFileUrl = ref('')
const generationSource = ref('')
const progressState = ref(null)
const generationStartedAt = ref(null)
const generationElapsedMs = ref(0)
let generationTicker = null
const PPT_SESSION_KEY = 'ppt-generate-session-v1'
const outlineStages = ['分析主题与受众', '检索参考资料', '起草页面结构', '整理可编辑大纲']
const OUTLINE_STAGE_THRESHOLDS = [0, 12000, 30000, 60000]
const outlineStageIndex = ref(0)
let outlineStagePinned = false
const outlineStartedAt = ref(null)
const outlineElapsedMs = ref(0)
let outlineTicker = null
let outlineAbort = null
let outlineRequestId = 0
const OUTLINE_TIMEOUT_MS = 5 * 60 * 1000
let outlineTimeoutTimer = null
let outlineTimedOut = false
const taskFeedback = useTaskFeedback('ppt')
const taskFeedbackState = taskFeedback.feedback
const taskFeedbackConnection = taskFeedback.connectionStatus
const hasTaskFeedback = taskFeedback.hasFeedback
const taskFeedbackActions = computed(() => {
  const status = taskFeedbackState.value.status
  if (status === 'running') return [{ key: 'cancel', label: '取消生成', variant: 'danger' }]
  if (status === 'failed' || status === 'paused') return [{ key: 'retry', label: '重新生成', variant: 'primary' }]
  if (status === 'completed') return [{ key: 'preview', label: '在线预览', variant: 'primary' }, { key: 'download', label: '下载 PPTX' }]
  return []
})

const taskFeedbackDisplay = computed(() => {
  const state = taskFeedbackState.value
  if (generationStartedAt.value === null) return state
  return { ...state, elapsedMs: Math.max(state.elapsedMs || 0, generationElapsedMs.value) }
})

function handleTaskFeedbackAction(action) {
  if (action === 'cancel') handleCancel()
  if (action === 'retry') {
    if (workflowStep.value === 3) generateApprovedOutline()
    else handleGenerate()
  }
  if (action === 'preview') goToPreview()
  if (action === 'download') downloadPpt()
}

// 文件上传相关
const uploadedFile = ref(null)
const uploadedMaterialId = ref(null)
const fileInputRef = ref(null)

// 历史记录相关
const showHistoryPanel = ref(false)
const historyList = ref([])
const loadingHistory = ref(false)
const loadingMoreHistory = ref(false)
const historyError = ref('')
const historyLoadMoreError = ref('')
const historyPage = ref(1)
const historyTotal = ref(0)
const loadingHistoryId = ref('')
const undoDelete = ref(null)
const HISTORY_PAGE_SIZE = 20
const historyHasMore = computed(() => historyList.value.length < historyTotal.value)
const historyRemaining = computed(() => Math.max(historyTotal.value - historyList.value.length, 0))

// 增量修改相关状态
const currentTaskId = ref('')

const templates = ref([
  { id: 'modern', name: '现代简约', color: 'linear-gradient(135deg, #2563eb 0%, #3b82f6 100%)' },
  { id: 'business', name: '商务专业', color: 'linear-gradient(135deg, #1e40af 0%, #3b82f6 100%)' },
  { id: 'tech', name: '科技蓝调', color: 'linear-gradient(135deg, #3b82f6 0%, #1d4ed8 100%)' },
  { id: 'creative', name: '创意设计', color: 'linear-gradient(135deg, #dc2626 0%, #ea580c 100%)' },
  { id: 'elegant', name: '优雅商务', color: 'linear-gradient(135deg, #7c3aed 0%, #a78bfa 100%)' },
  { id: 'minimal', name: '极简主义', color: 'linear-gradient(135deg, #f5f7fa 0%, #c3cfe2 100%)' },
  { id: 'academic', name: '学术研究', color: 'linear-gradient(135deg, #0369a1 0%, #0c4a6e 100%)' },
  { id: 'education', name: '教育培训', color: 'linear-gradient(135deg, #16a34a 0%, #15803d 100%)' },
  { id: 'medical', name: '医疗健康', color: 'linear-gradient(135deg, #059669 0%, #047857 100%)' }
])

let ws = null
let reconnectTimer = null
let reconnectAttempts = 0
let intentionalSocketClose = false
const MAX_RECONNECT_ATTEMPTS = 3
const TASK_POLL_INTERVAL = 3000
let taskPollTimer = null

async function downloadBlob(blob, filename) {
  const url = URL.createObjectURL(blob)
  const anchor = document.createElement('a')
  anchor.href = url
  anchor.download = filename
  document.body.appendChild(anchor)
  anchor.click()
  document.body.removeChild(anchor)
  URL.revokeObjectURL(url)
}

async function downloadPpt() {
  if (!currentTaskId.value) return
  try {
    await downloadBlob(await api.ppt.downloadPPT(currentTaskId.value), `presentation_${currentTaskId.value}.pptx`)
  } catch (error) {
    ElMessage.error('PPTX 下载失败：' + error.message)
  }
}

async function downloadHistory(taskId) {
  try {
    await downloadBlob(await api.ppt.downloadPPT(taskId), `presentation_${taskId}.pptx`)
  } catch (error) {
    ElMessage.error('下载失败：' + error.message)
  }
}

const canGenerate = computed(() => {
  return (topic.value.trim().length > 0 || uploadedFile.value) && topic.value.length <= 2000
})

const topicOverLimit = computed(() => Math.max(0, topic.value.length - 2000))

// 下拉框为「自动」时，从主题文字里识别用户明确写出的页数，例如「一份 4 页的培训 PPT」。
const TOPIC_SLIDE_COUNT_PATTERN = /(\d{1,2})\s*页/
function slideCountFromTopic(text) {
  const match = String(text || '').match(TOPIC_SLIDE_COUNT_PATTERN)
  if (!match) return null
  const value = Number(match[1])
  return Number.isFinite(value) && value >= 1 && value <= 50 ? value : null
}

const requestedSlideCount = computed(() => {
  if (slideCount.value !== 'auto') {
    const explicit = Number(slideCount.value)
    return Number.isFinite(explicit) && explicit > 0 ? explicit : null
  }
  return slideCountFromTopic(topic.value)
})

const slideCountNotice = computed(() => {
  const requested = requestedSlideCount.value
  if (!requested || workflowStep.value < 2) return ''
  const actualTotal = outlineSlides.value.length + 1
  if (actualTotal === requested) return ''
  return `已按主题优化为总页数 ${actualTotal}（含封面），与要求的 ${requested} 页不同，可手动调整页面或重新生成。`
})

const outlineCanApprove = computed(() => outlineSlides.value.length > 0 && outlineSlides.value.every(isOutlineSlideValid))

// 后端渲染阶段只上报阶段文案，没有稳定的百分比区间；此时用不定长进度条，
// 避免把 8% 当作真实进度长时间冻结后直接跳到 100%。
const generationPercent = computed(() => {
  const raw = progressState.value?.progress
  if (raw == null) return null
  const value = raw <= 1 ? raw * 100 : raw
  const rounded = Math.round(value)
  if (rounded <= 0 || rounded >= 100) return rounded >= 100 ? 100 : null
  return Math.min(100, Math.max(1, rounded))
})

const GENERATION_STAGE_LABELS = {
  starting: '正在创建任务',
  pending: '排队等待处理',
  running: '正在渲染页面',
  rendering: '正在渲染页面',
  assets: '正在准备素材',
  planning: '正在规划内容',
  completed: '生成完成',
}

const generationStage = computed(() => {
  const stage = progressState.value?.step
  if (!stage) return '正在创建任务'
  return GENERATION_STAGE_LABELS[stage] || stage
})

function formatDuration(durationMs) {
  const totalSeconds = Math.floor(durationMs / 1000)
  const minutes = Math.floor(totalSeconds / 60)
  const seconds = String(totalSeconds % 60).padStart(2, '0')
  return `${minutes}:${seconds}`
}

const formattedElapsed = computed(() => formatDuration(generationElapsedMs.value))
const formattedOutlineElapsed = computed(() => formatDuration(outlineElapsedMs.value))
const outlineStatusHint = computed(() => {
  if (outlineElapsedMs.value >= 60000) return '正在深度生成完整大纲，长文档耗时更长，请保持页面打开'
  if (outlineElapsedMs.value >= 30000) return '正在整理页面结构和要点，复杂主题会多花一些时间'
  return ''
})

function startGenerationTimer(startedAt = null) {
  stopGenerationTimer()
  const start = Number.isFinite(startedAt) ? startedAt : Date.now()
  generationStartedAt.value = start
  generationElapsedMs.value = Math.max(0, Date.now() - start)
  generationTicker = setInterval(() => {
    if (generationStartedAt.value) {
      generationElapsedMs.value = Math.max(0, Date.now() - generationStartedAt.value)
    }
  }, 1000)
}

function stopGenerationTimer() {
  if (generationTicker !== null) {
    clearInterval(generationTicker)
    generationTicker = null
  }
}

const currentRenderingIndex = computed(() => {
  const message = progressState.value?.message || ''
  const match = message.match(/第\s*(\d+)\s*页/)
  return match ? Number(match[1]) - 1 : -1
})

let localSlideSequence = 0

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

function normalizeOutlineSlides(slides) {
  return (slides || []).map((slide, position) => ({
    ...slide,
    position,
    slide_type: slide.slide_type || 'key_points',
    narrative_role: slide.narrative_role || 'opportunity_map',
    content_blocks: slide.content_blocks?.length
      ? slide.content_blocks.map(block => ({ type: 'text', metadata: {}, ...block }))
      : [{ type: 'text', content: '', metadata: {} }],
  }))
}

function isOutlineSlideValid(slide) {
  return Boolean(
    slide.title?.trim()
    && slide.key_message?.trim()
    && slide.content_blocks?.some(block => block.content?.trim())
  )
}

function slideValidationMessages(slide) {
  const messages = []
  if (!slide.title?.trim()) messages.push('请填写页面标题')
  if (!slide.key_message?.trim()) messages.push('请填写页面核心结论')
  if (!slide.content_blocks?.some(block => block.content?.trim())) messages.push('请填写有效页面内容')
  return messages
}

function reindexOutlineSlides() {
  outlineSlides.value.forEach((slide, position) => {
    slide.position = position
  })
}

function addOutlineSlide() {
  if (outlineSlides.value.length >= 49) return
  outlineSlides.value.push({
    id: `draft-slide-${Date.now()}-${localSlideSequence++}`,
    position: outlineSlides.value.length,
    slide_type: 'key_points',
    narrative_role: 'opportunity_map',
    evidence_sources: [],
    title: '',
    key_message: '',
    content_blocks: [{ type: 'text', content: '', metadata: {} }],
    asset_intent: null,
    speaker_notes: '',
  })
}

function addContentBlock(slide) {
  if (!slide.content_blocks) slide.content_blocks = []
  if (slide.content_blocks.length >= 6) return
  slide.content_blocks.push({ type: 'text', content: '', metadata: {} })
}

function removeOutlineSlide(index) {
  if (outlineSlides.value.length <= 1) return
  outlineSlides.value.splice(index, 1)
  reindexOutlineSlides()
}

function moveOutlineSlide(index, direction) {
  const target = index + direction
  if (target < 0 || target >= outlineSlides.value.length) return
  const [slide] = outlineSlides.value.splice(index, 1)
  outlineSlides.value.splice(target, 0, slide)
  reindexOutlineSlides()
}

function goBack() {
  router.push('/')
}

function goToPreview(mode = '') {
  const fromUrl = String(generatedFileUrl.value || '').match(/\/pptx\/download\/([^/?#]+)/)
  const pptId = currentTaskId.value || fromUrl?.[1] || ''
  if (!pptId) {
    ElMessage.warning('还没有可修改的成品，请先完成生成')
    return
  }
  if (mode === 'edit') {
    router.push({ path: `/ppt-preview/${pptId}`, query: { panel: 'edit' } })
    return
  }
  router.push(`/ppt-preview/${pptId}`)
}

async function downloadPdf() {
  if (!currentTaskId.value) return
  try {
    const blob = await api.ppt.downloadPDF(currentTaskId.value)
    const url = URL.createObjectURL(blob)
    const a = document.createElement('a')
    a.href = url
    a.download = `presentation_${currentTaskId.value}.pdf`
    document.body.appendChild(a)
    a.click()
    document.body.removeChild(a)
    URL.revokeObjectURL(url)
  } catch (e) {
    console.error('PDF 下载失败:', e)
    ElMessage.error('PDF 下载失败：' + e.message)
  }
}

async function loadTemplates() {
  templateListError.value = false
  try {
    const result = await api.ppt.getTemplates()
    if (result.templates && result.templates.length > 0) {
      templates.value = result.templates.map(t => ({
        id: t.id,
        name: t.name_zh || t.name,
        description: t.description,
        scenarios: t.scenarios,
        color: `linear-gradient(135deg, ${t.primary_color || '#667eea'} 0%, ${t.primary_color || '#764ba2'}80 100%)`
      }))
    } else templateListError.value = true
  } catch {
    templateListError.value = true
  }
}

async function loadRecommendation() {
  if (recommendationLoading.value) return
  recommendationLoading.value = true
  try {
    const result = await api.ppt.getTemplates(null, { topic: recommendationTopic.value, scenario: outlineDraft.value?.scenario })
    templateRecommendation.value = result.scenario && Array.isArray(result.templates) && result.templates.length
      ? result : null
  } catch {
    templateRecommendation.value = null
  } finally {
    recommendationLoading.value = false
  }
}

// 文件上传相关函数
function triggerFileInput() {
  fileInputRef.value?.click()
}

function handleFileSelect(e) {
  const file = e.target.files?.[0]
  if (file) setUploadedFile(file)
}

function handleFileDrop(e) {
  const file = e.dataTransfer.files?.[0]
  if (file) setUploadedFile(file)
}

function setUploadedFile(file) {
  const maxSize = 50 * 1024 * 1024
  if (file.size > maxSize) {
    ElMessage.error('文件过大，最大支持 50MB')
    return
  }
  uploadedFile.value = file
  uploadedMaterialId.value = null
}

function removeFile() {
  uploadedFile.value = null
  uploadedMaterialId.value = null
  if (fileInputRef.value) fileInputRef.value.value = ''
}

function formatFileSize(bytes) {
  if (bytes < 1024) return bytes + ' B'
  if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + ' KB'
  return (bytes / (1024 * 1024)).toFixed(1) + ' MB'
}

// 历史记录相关函数
function historyTitle(item) {
  return item?.title || item?.topic || '未命名'
}

function historyActionLabel(item) {
  if (item?.outline_id) return '载入大纲'
  return item?.has_file === false ? '载入主题' : '打开成品'
}

function historyTime(item) {
  if (!item?.created_at) return ''
  const date = new Date(item.created_at)
  return Number.isNaN(date.getTime()) ? '' : date.toLocaleString('zh-CN')
}

async function toggleHistory() {
  showHistoryPanel.value = !showHistoryPanel.value
  if (showHistoryPanel.value) await loadHistory()
}

async function loadHistory() {
  if (loadingHistory.value || loadingMoreHistory.value) return
  loadingHistory.value = true
  historyError.value = ''
  historyLoadMoreError.value = ''
  try {
    const result = await api.ppt.getHistory(1, HISTORY_PAGE_SIZE)
    const records = (result.records || []).map(item => ({ ...item }))
    historyList.value = records
    historyPage.value = Number(result.page) || 1
    historyTotal.value = Number.isFinite(Number(result.total))
      ? Number(result.total)
      : records.length
    hydrateHistorySlideCounts(historyList.value)
  } catch (e) {
    historyList.value = []
    historyPage.value = 1
    historyTotal.value = 0
    historyError.value = e.message || '加载历史失败'
  } finally {
    loadingHistory.value = false
  }
}

async function loadMoreHistory() {
  if (loadingHistory.value || loadingMoreHistory.value || !historyHasMore.value) return
  loadingMoreHistory.value = true
  historyLoadMoreError.value = ''
  try {
    const nextPage = historyPage.value + 1
    const result = await api.ppt.getHistory(nextPage, HISTORY_PAGE_SIZE)
    const records = (result.records || []).map(item => ({ ...item }))
    const knownIds = new Set(historyList.value.map(item => item.task_id))
    const appended = records.filter(item => !knownIds.has(item.task_id))
    historyList.value = [...historyList.value, ...appended]
    historyPage.value = Number(result.page) || nextPage
    historyTotal.value = Number.isFinite(Number(result.total))
      ? Number(result.total)
      : historyList.value.length
    hydrateHistorySlideCounts(appended)
  } catch (e) {
    historyLoadMoreError.value = e.message || '加载更多失败，请重试'
  } finally {
    loadingMoreHistory.value = false
  }
}

function historySlideCount(item) {
  const actual = Number(item.actual_slide_count)
  return Number.isFinite(actual) && actual > 0 ? actual : (item.slide_count || '-')
}

async function hydrateHistorySlideCounts(records) {
  await Promise.all(records.map(async item => {
    if (!item.task_id || item.has_file === false) return
    try {
      const slides = await api.ppt.getPPTSlides(item.task_id)
      const actual = Number(slides?.slide_count)
      if (Number.isFinite(actual) && actual > 0) item.actual_slide_count = actual
    } catch {
      // 单条预览数据不可用时保留历史接口返回的页数。
    }
  }))
}

async function loadFromHistory(item) {
  loadingHistoryId.value = item.task_id || ''
  try {
    if (item.task_id && item.has_file !== false && item.actual_slide_count == null) {
      try {
        const slides = await api.ppt.getPPTSlides(item.task_id)
        const actual = Number(slides?.slide_count)
        if (Number.isFinite(actual) && actual > 0) item.actual_slide_count = actual
      } catch {
        // 页数同步失败不影响加载已生成的文件。
      }
    }

    topic.value = item.topic || item.title || ''
    if (item.template || item.template_id) {
      selectedTemplate.value = item.template || item.template_id
    }
    slideCount.value = item.slide_count ? String(item.slide_count) : 'auto'
    if (item.outline_id) {
      try {
        const outline = await api.ppt.getOutline(item.outline_id, item.outline_version || undefined)
        outlineDraft.value = outline
        outlineSlides.value = normalizeOutlineSlides(outline.slides)
        automaticSelection.value = false
        if (outline.template_id) selectedTemplate.value = outline.template_id
        outlineDrafting.value = false
        outlineSaving.value = false
        generating.value = false
        currentTaskId.value = ''
        generatedFileUrl.value = ''
        generatedSlides.value = []
        generationSource.value = ''
        templateRecommendation.value = null
        workflowStep.value = 2
        loadRecommendation()
        showHistoryPanel.value = false
        ElMessage.success('已载入历史大纲，可修改后重新生成')
        return
      } catch {
        // 旧记录的大纲可能已清理，继续回退到成品或主题恢复。
      }
    }
    if (item.task_id && item.has_file !== false) {
      currentTaskId.value = item.task_id
      generatedFileUrl.value = `/api/v1/pptx/download/${item.task_id}`
      generating.value = false
    } else {
      // 没有成品文件的旧记录只恢复主题，先清掉上一份成功结果，避免用户以为改了当前这份。
      currentTaskId.value = ''
      generatedFileUrl.value = ''
      generatedSlides.value = []
      generationSource.value = ''
      generating.value = false
    }
    showHistoryPanel.value = false
    if (item.has_file === false) {
      ElMessage.info('已恢复主题内容，这份历史记录没有成品文件，可重新生成')
    } else {
      ElMessage.success('已加载历史记录')
    }
  } finally {
    loadingHistoryId.value = ''
  }
}

function previewHistory(item) {
  if (!item?.task_id || item.has_file === false) return
  showHistoryPanel.value = false
  router.push(`/ppt-preview/${item.task_id}`)
}

function clearUndoDelete() {
  if (undoDelete.value?.timer) clearTimeout(undoDelete.value.timer)
  undoDelete.value = null
}

async function deleteHistory(item) {
  const taskId = typeof item === 'string' ? item : item?.task_id
  if (!taskId) return
  const title = typeof item === 'string' ? '这份 PPT' : historyTitle(item)
  try {
    await ElMessageBox.confirm(
      '删除后可在提示条中撤销，确定删除这份 PPT？',
      '删除 PPT',
      { confirmButtonText: '删除', cancelButtonText: '取消', type: 'warning' },
    )
  } catch {
    return
  }
  try {
    const result = await api.ppt.deleteHistory(taskId)
    if (!result?.success) {
      ElMessage.error('删除失败')
      return
    }
    const beforeDelete = historyList.value.length
    historyList.value = historyList.value.filter(h => h.task_id !== taskId)
    if (historyList.value.length < beforeDelete) {
      historyTotal.value = Math.max(0, historyTotal.value - 1)
    }
    clearUndoDelete()
    undoDelete.value = {
      trashId: result.trash_id,
      taskId,
      title,
      timer: setTimeout(() => {
        if (undoDelete.value?.taskId === taskId) undoDelete.value = null
      }, 8000),
    }
    ElMessage.success('已删除，可在 8 秒内撤销')
  } catch (e) {
    ElMessage.error('删除失败：' + e.message)
  }
}

async function undoDeletedHistory() {
  const pending = undoDelete.value
  if (!pending?.trashId) return
  if (pending.timer) clearTimeout(pending.timer)
  try {
    await api.ppt.restoreHistory(pending.trashId)
    undoDelete.value = null
    await loadHistory()
    ElMessage.success('已撤销删除')
  } catch (e) {
    ElMessage.error('撤销失败：' + e.message)
  }
}

function clearReconnectTimer() {
  if (reconnectTimer !== null) {
    clearTimeout(reconnectTimer)
    reconnectTimer = null
  }
}

function closeWebSocket() {
  intentionalSocketClose = true
  clearReconnectTimer()
  if (ws) {
    ws.close(1000)
    ws = null
  }
}

function scheduleWebSocketReconnect(taskId) {
  if (!generating.value || intentionalSocketClose || reconnectTimer !== null) return
  reconnectAttempts += 1
  if (reconnectAttempts > MAX_RECONNECT_ATTEMPTS) {
    // WebSocket 恢复失败时保留任务状态，改用 REST 轮询等待终态。
    startTaskPolling(taskId)
    taskFeedback.markDisconnected('进度连接已断开，正在通过任务状态接口继续同步')
    return
  }

  taskFeedback.markReconnecting(`连接中断，正在进行第 ${reconnectAttempts} 次恢复`)
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null
    connectWebSocket(taskId)
  }, Math.min(4000, 500 * (2 ** (reconnectAttempts - 1))))
}

function resultFromPptEvent(data) {
  return data.result ?? data.payload?.result ?? data.payload ?? data.state?.result ?? null
}

function applyPptResult(rawResult) {
  if (!rawResult) return
  try {
    const resultData = typeof rawResult === 'string' ? JSON.parse(rawResult) : rawResult
    if (resultData.slides) generatedSlides.value = resultData.slides
    if (resultData.ppt_id || resultData.filename) {
      const pid = resultData.ppt_id || resultData.filename.replace('.pptx', '')
      currentTaskId.value = pid
      generatedFileUrl.value = `/api/v1/pptx/download/${pid}`
    }
    generationSource.value = resultData.generation_source || ''
  } catch (error) {
    console.warn('解析结果数据失败:', error)
  }
}

function stopTaskPolling() {
  if (taskPollTimer !== null) {
    clearInterval(taskPollTimer)
    taskPollTimer = null
  }
}

function applyPolledTaskStatus(task) {
  if (!task || !generating.value) return
  const status = String(task.status || '').toLowerCase()
  if (['success', 'completed', 'failed', 'timeout', 'cancelled'].includes(status)) {
    const createdAt = parseTaskTime(task.created_at)
    const completedAt = parseTaskTime(task.completed_at)
    if (Number.isFinite(createdAt) && Number.isFinite(completedAt) && completedAt >= createdAt) {
      generationElapsedMs.value = Math.max(generationElapsedMs.value, completedAt - createdAt)
    }
  } else if (generationStartedAt.value === null) {
    const createdAt = parseTaskTime(task.created_at)
    if (Number.isFinite(createdAt)) startGenerationTimer(createdAt)
  }
  const message = task.progress_message || ''
  if (message) {
    progressState.value = {
      progress: typeof task.progress === 'number' ? task.progress / 100 : progressState.value?.progress ?? null,
      step: progressState.value?.step || status,
      message,
    }
  }
  if (status === 'success' || status === 'completed') {
    finishGenerationSuccess(task.result)
  } else if (status === 'failed' || status === 'timeout') {
    finishGenerationFailure(task.error_message || 'PPT 生成失败')
  } else if (status === 'cancelled') {
    stopTaskPolling()
    stopGenerationTimer()
    generating.value = false
    progressState.value = null
    taskFeedback.update({ status: 'cancelled', step: 'cancelled', nextAction: '调整内容后重新生成' })
  }
}

function parseTaskTime(value) {
  if (!value) return NaN
  const text = String(value).trim().replace(' ', 'T')
  // Backend task timestamps are naive UTC; add Z so other timezones stay correct.
  return Date.parse(/(Z|[+-]\d{2}:?\d{2})$/.test(text) ? text : `${text}Z`)
}

function fetchTaskStatus(taskId) {
  // createTaskClient 是展开挂载的，根级 api.getTask 才是实际方法；兼容命名空间写法。
  if (typeof api.getTask === 'function') return api.getTask(taskId)
  if (typeof api.task?.getTask === 'function') return api.task.getTask(taskId)
  return Promise.resolve(null)
}

function startTaskPolling(taskId) {
  if (!hasTaskStatusApi()) return
  stopTaskPolling()
  taskPollTimer = setInterval(() => {
    if (!generating.value) {
      stopTaskPolling()
      return
    }
    fetchTaskStatus(taskId).then(applyPolledTaskStatus).catch(() => {})
  }, TASK_POLL_INTERVAL)
}

function hasTaskStatusApi() {
  return typeof api.getTask === 'function' || typeof api.task?.getTask === 'function'
}

function finishGenerationSuccess(result) {
  stopTaskPolling()
  stopGenerationTimer()
  if (generationStartedAt.value !== null) {
    generationElapsedMs.value = Math.max(0, Date.now() - generationStartedAt.value)
  }
  taskFeedback.complete({
    stage: 'PPT 生成完成',
    progress: 100,
    elapsedMs: generationElapsedMs.value,
    nextAction: '预览或下载演示文稿',
  })
  generating.value = false
  applyPptResult(result)
  closeWebSocket()
}

function finishGenerationFailure(message) {
  stopTaskPolling()
  stopGenerationTimer()
  taskFeedback.fail(message || '生成失败', { stage: 'PPT 生成失败', nextAction: '检查内容后重新生成' })
  generating.value = false
  closeWebSocket()
}

function connectWebSocket(taskId) {
  const wsTaskId = taskId
  const protocol = window.location.protocol === 'https:' ? 'wss:' : 'ws:'
  const token = getToken()
  const params = new URLSearchParams({ token: token || '' })
  if (taskFeedback.lastSequence.value !== null) {
    params.set('after_sequence', String(taskFeedback.lastSequence.value))
  }
  const wsUrl = `${protocol}//${window.location.host}/api/v1/ws/ppt/${taskId}?${params}`

  intentionalSocketClose = false
  ws = new WebSocket(wsUrl)

  ws.onopen = () => taskFeedback.markConnected()

  ws.onmessage = (event) => {
    try {
      const data = JSON.parse(event.data)
      const updateResult = taskFeedback.update(data)
      if (updateResult.gap) {
        ws?.close(4000, 'event sequence gap')
        return
      }
      if (!updateResult.applied) return
      reconnectAttempts = 0
      const normalized = taskFeedback.feedback.value
      progressState.value = {
        progress: normalized.progress === null ? 0 : normalized.progress / 100,
        step: normalized.stage,
        message: data.message ?? data.payload?.message ?? ''
      }

      if (normalized.status === 'completed') {
        finishGenerationSuccess(resultFromPptEvent(data))
        ElMessage.success('PPT 生成完成！')
      } else if (normalized.status === 'failed') {
        finishGenerationFailure(normalized.error || data.error || data.message || '未知错误')
        ElMessage.error('生成失败：' + (data.error || data.message || '未知错误'))
      } else if (normalized.status === 'paused' && ['cancelled', 'canceled', 'stopped'].includes(
        String(data.status ?? data.step ?? data.payload?.status ?? data.payload?.step ?? '').toLowerCase()
      )) {
        stopGenerationTimer()
        taskFeedback.update({ status: 'cancelled', step: 'cancelled', nextAction: '调整内容后重新生成' })
        generating.value = false
        closeWebSocket()
      }
    } catch (error) {
      console.error('WebSocket 消息解析失败:', error)
    }
  }

  ws.onerror = () => {
    if (generating.value && !intentionalSocketClose) {
      taskFeedback.markReconnecting('PPT 进度连接中断，正在恢复')
      startTaskPolling(wsTaskId)
    }
  }
  ws.onclose = (event) => {
    ws = null
    if (event.code !== 1000 && generating.value && !intentionalSocketClose) scheduleWebSocketReconnect(taskId)
  }
}

function applyOutlineStreamEvent(event) {
  if (!event || typeof event !== 'object') return
  if (event.type === 'stage') {
    const index = typeof event.index === 'number' ? event.index : outlineStages.indexOf(event.label)
    if (index >= 0) {
      outlineStagePinned = true
      outlineStageIndex.value = index
    }
    return
  }
  if (event.type === 'retry') {
    outlineSlides.value = []
    return
  }
  if (event.type === 'slide' && event.slide) {
    const existing = outlineSlides.value || []
    const next = existing.some(slide => slide.id && slide.id === event.slide.id)
      ? existing.map(slide => (slide.id === event.slide.id ? { ...slide, ...event.slide } : slide))
      : [...existing, event.slide]
    outlineSlides.value = normalizeOutlineSlides(next)
  }
}

function isOutlineRequestCanceled(error) {
  return error?.name === 'AbortError' || error?.isCanceled || error?.code === 'REQUEST_ABORTED'
}

async function handleGenerate({ resume = false } = {}) {
  if (!canGenerate.value || generating.value) return
  if (!apiKeyStore.hasSiliconflowKey) {
    await apiKeyStore.ensureKeysLoaded?.()
  }
  if (!apiKeyStore.hasSiliconflowKey) {
    ElMessage.error('请先配置 API Key/接口密钥后再使用')
    router.push('/settings')
    return
  }

  if (workflowStep.value === 1) {
    const requestId = ++outlineRequestId
    startOutlineStages()
    outlineDrafting.value = true
    outlineSaving.value = true
    if (!resume) outlineSlides.value = []
    try {
      if (uploadedFile.value && !uploadedMaterialId.value) {
        const uploaded = await api.uploadFile(uploadedFile.value)
        uploadedMaterialId.value = uploaded.id
      }
      if (requestId !== outlineRequestId) return
      const outlinePayload = {
        topic: topic.value.trim() || uploadedFile.value?.name || '未命名演示',
        description: topic.value.trim(),
        template_id: selectedTemplate.value,
        api_key_token: apiKeyStore.siliconflowKey?.token || null,
        material_file_ids: uploadedMaterialId.value ? [uploadedMaterialId.value] : [],
      }
      if (requestedSlideCount.value) outlinePayload.num_slides = requestedSlideCount.value
      outlineAbort?.abort()
      outlineAbort = typeof AbortController === 'function' ? new AbortController() : null
      outlineTimedOut = false
      if (outlineTimeoutTimer !== null) clearTimeout(outlineTimeoutTimer)
      outlineTimeoutTimer = setTimeout(() => {
        outlineTimedOut = true
        outlineAbort?.abort()
      }, OUTLINE_TIMEOUT_MS)
      persistSession()
      const draft = await api.ppt.createOutline(outlinePayload, {
        signal: outlineAbort?.signal,
        onEvent: applyOutlineStreamEvent,
      })
      if (requestId !== outlineRequestId) return
      outlineDraft.value = draft
      automaticSelection.value = selectedTemplate.value === 'auto'
      if (draft.template_id) selectedTemplate.value = draft.template_id
      recommendationTopic.value = topic.value.trim() || uploadedFile.value?.name || '未命名演示'
      templateRecommendation.value = null
      outlineSlides.value = normalizeOutlineSlides(draft.slides)
      outlineDrafting.value = false
      workflowStep.value = 2
      ElMessage.success('大纲已生成，请审阅页面结构')
      loadRecommendation()
    } catch (e) {
      if (isOutlineRequestCanceled(e)) {
        if (outlineTimedOut) ElMessage.error('大纲生成超时，请重试或减少上传文件内容')
        return
      }
      ElMessage.error('大纲生成失败：' + e.message)
    } finally {
      if (outlineTimeoutTimer !== null) {
        clearTimeout(outlineTimeoutTimer)
        outlineTimeoutTimer = null
      }
      if (requestId === outlineRequestId) {
        stopOutlineStages()
        outlineDrafting.value = false
        outlineSaving.value = false
      }
    }
    return
  }
}

function cancelOutlineDrafting() {
  if (!outlineDrafting.value) return
  outlineRequestId += 1
  outlineAbort?.abort()
  if (outlineTimeoutTimer !== null) {
    clearTimeout(outlineTimeoutTimer)
    outlineTimeoutTimer = null
  }
  stopOutlineStages()
  outlineDrafting.value = false
  outlineSaving.value = false
  ElMessage.info('已取消大纲生成')
}

async function approveOutline() {
  if (!outlineDraft.value || !outlineCanApprove.value) return
  outlineSaving.value = true
  try {
    reindexOutlineSlides()
    const updated = await api.ppt.updateOutline(outlineDraft.value.id, { slides: outlineSlides.value })
    const approved = await api.ppt.approveOutline(updated.id)
    outlineDraft.value = approved
    outlineSlides.value = normalizeOutlineSlides(approved.slides)
    workflowStep.value = 3
    ElMessage.success('大纲已批准，正在开始生成')
    await generateApprovedOutline()
  } catch (e) {
    ElMessage.error('大纲审批失败：' + e.message)
  } finally {
    outlineSaving.value = false
  }
}

async function generateApprovedOutline() {
  if (!outlineDraft.value || generating.value) return
  generating.value = true
  generatedSlides.value = []
  generatedFileUrl.value = ''
  generationSource.value = ''
  progressState.value = { progress: null, step: 'starting', message: '正在创建任务...' }
  startGenerationTimer()
  reconnectAttempts = 0
  intentionalSocketClose = false
  taskFeedback.reset()
  taskFeedback.start({ status: 'running', step: '正在创建 PPT 任务', progress: 0 })

  try {
    let result

    if (outlineDraft.value) {
      result = await api.ppt.generateFromOutline(
        outlineDraft.value.id,
        qualityMode.value,
        outlineDraft.value.version,
        {
          output_format: outputFormat.value,
          auto_images: autoImages.value,
          enable_animation: enableAnimation.value,
          api_key_token: apiKeyStore.siliconflowKey?.token || null,
        },
      )
    } else {

    if (uploadedFile.value) {
      // 文件上传模式：使用 FormData
      const formData = new FormData()
      formData.append('file', uploadedFile.value)
      formData.append('template', selectedTemplate.value)
      formData.append('slide_count', String(requestedSlideCount.value ?? 10))
      formData.append('output_format', outputFormat.value)
      formData.append('extra_prompt', topic.value.trim())
      formData.append('api_key_token', apiKeyStore.siliconflowKey?.token || '')

      const token = getToken() || ''
      const resp = await fetch('/api/v1/pptx/generate_from_file', {
        method: 'POST',
        headers: { 'Authorization': `Bearer ${token}` },
        body: formData,
      })
      result = await resp.json()
      if (!resp.ok) throw new Error(result.detail || '上传失败')
    } else {
      // 文本模式
      const fullPrompt = buildFullPrompt()
      result = await api.ppt.createPptTask(fullPrompt, null, apiKeyStore.siliconflowKey?.token, {
        template_id: selectedTemplate.value,
        slide_count: requestedSlideCount.value ?? 10,
        auto_images: autoImages.value,
        enable_animation: enableAnimation.value,
        output_format: outputFormat.value,
      })
    }
    }

    if (result && result.task_id) {
      currentTaskId.value = result.task_id
      connectWebSocket(result.task_id)
      startTaskPolling(result.task_id)
      ElMessage.success('任务已创建，正在生成中...')
    } else {
      ElMessage.error('创建 PPT 任务失败，请稍后重试')
      taskFeedback.fail('创建 PPT 任务失败，请稍后重试', { stage: '任务创建失败', nextAction: '检查内容后重新生成' })
      stopGenerationTimer()
      generating.value = false
    }
  } catch (e) {
    console.error('PPT 生成失败:', e)
    ElMessage.error('生成失败：' + e.message)
    taskFeedback.fail(e, { stage: '任务创建失败', nextAction: '检查内容后重新生成' })
    stopGenerationTimer()
    progressState.value = null
    generating.value = false
  }
}

async function handleCancel() {
  if (!generating.value) return
  try {
    await api.ppt.cancelPptTask(currentTaskId.value)
    stopTaskPolling()
    closeWebSocket()
    stopGenerationTimer()
    generating.value = false
    progressState.value = null
    taskFeedback.update({ status: 'cancelled', step: 'cancelled', nextAction: '调整内容后重新生成' })
    ElMessage.info('已取消生成')
  } catch {
    stopGenerationTimer()
    generating.value = false
  }
}

function buildFullPrompt() {
  const tpl = templates.value.find(t => t.id === selectedTemplate.value)
  const features = []
  if (autoImages.value) features.push('自动配图')
  if (enableAnimation.value) features.push('动画效果')

  let prompt = `${topic.value.trim()}\n\n`
  prompt += `模板风格：${tpl?.name || '默认'}\n`
  prompt += requestedSlideCount.value ? `幻灯片数量：${requestedSlideCount.value}页\n` : '幻灯片数量：按主题自动决定\n'
  if (features.length > 0) prompt += `特殊要求：${features.join('、')}\n`
  return prompt
}

function startOutlineStages() {
  stopOutlineStages()
  outlineStagePinned = false
  outlineStageIndex.value = 0
  outlineStartedAt.value = Date.now()
  outlineElapsedMs.value = 0
  outlineTicker = setInterval(() => {
    if (outlineStartedAt.value !== null) {
      outlineElapsedMs.value = Math.max(0, Date.now() - outlineStartedAt.value)
      if (!outlineStagePinned) {
        let index = 0
        OUTLINE_STAGE_THRESHOLDS.forEach((threshold, thresholdIndex) => {
          if (outlineElapsedMs.value >= threshold) index = thresholdIndex
        })
        outlineStageIndex.value = index
      }
    }
  }, 1000)
}

function stopOutlineStages() {
  if (outlineTicker !== null) {
    clearInterval(outlineTicker)
    outlineTicker = null
  }
}

function persistSession() {
  try {
    sessionStorage.setItem(PPT_SESSION_KEY, JSON.stringify({
      workflowStep: workflowStep.value,
      topic: topic.value,
      slideCount: slideCount.value,
      selectedTemplate: selectedTemplate.value,
      automaticSelection: automaticSelection.value,
      outputFormat: outputFormat.value,
      autoImages: autoImages.value,
      enableAnimation: enableAnimation.value,
      qualityMode: qualityMode.value,
      outlineDraft: outlineDraft.value,
      outlineSlides: outlineSlides.value,
      outlineDrafting: outlineDrafting.value,
      outlineStageIndex: outlineStageIndex.value,
      uploadedMaterialId: uploadedMaterialId.value,
      generating: generating.value,
      generationStartedAt: generationStartedAt.value,
      generatedFileUrl: generatedFileUrl.value,
      generationSource: generationSource.value,
      generatedSlides: generatedSlides.value,
      currentTaskId: currentTaskId.value,
      progressState: progressState.value,
    }))
  } catch (error) {
    console.warn('保存 PPT 会话失败:', error)
  }
}

function restoreSession() {
  try {
    const raw = sessionStorage.getItem(PPT_SESSION_KEY)
    return raw ? JSON.parse(raw) : null
  } catch {
    return null
  }
}

function applySession(saved) {
  if (!saved || typeof saved !== 'object') return
  workflowStep.value = saved.workflowStep || 1
  topic.value = saved.topic || ''
  slideCount.value = saved.slideCount || 'auto'
  selectedTemplate.value = saved.selectedTemplate || selectedTemplate.value
  automaticSelection.value = Boolean(saved.automaticSelection)
  outputFormat.value = saved.outputFormat || 'pptx'
  autoImages.value = saved.autoImages !== false
  enableAnimation.value = saved.enableAnimation !== false
  qualityMode.value = saved.qualityMode || 'standard'
  outlineDraft.value = saved.outlineDraft || null
  outlineSlides.value = normalizeOutlineSlides(saved.outlineSlides || [])
  uploadedMaterialId.value = saved.uploadedMaterialId || null
  outlineStageIndex.value = Number.isInteger(saved.outlineStageIndex) ? saved.outlineStageIndex : 0
  outlineDrafting.value = Boolean(saved.outlineDrafting && !saved.outlineDraft)
  generatedFileUrl.value = saved.generatedFileUrl || ''
  generationSource.value = saved.generationSource || ''
  generatedSlides.value = saved.generatedSlides || []
  currentTaskId.value = saved.currentTaskId || ''
  progressState.value = saved.progressState || null
  generationStartedAt.value = Number.isFinite(saved.generationStartedAt) ? saved.generationStartedAt : null
  generating.value = Boolean(saved.generating && saved.currentTaskId && !saved.generatedFileUrl)
}

watch(
  [workflowStep, topic, slideCount, selectedTemplate, outlineDraft, outlineSlides, outlineDrafting, outlineStageIndex, uploadedMaterialId, generating, generatedFileUrl, generatedSlides, currentTaskId, progressState, qualityMode, outputFormat, autoImages, enableAnimation, automaticSelection],
  persistSession,
  { deep: true },
)

onMounted(async () => {
  loadTemplates()
  if (typeof route.query.task_id === 'string' && route.query.task_id) {
    currentTaskId.value = route.query.task_id
    generating.value = true
    taskFeedback.reset()
    taskFeedback.start({ status: 'running', step: '正在恢复 PPT 导出进度', progress: 0 })
    // Seed the elapsed timer from the task timestamp before the socket can
    // deliver a terminal event, otherwise restored decks show "耗时 0:00".
    const task = await fetchTaskStatus(currentTaskId.value).catch(() => null)
    const status = String(task?.status || '').toLowerCase()
    const createdAt = parseTaskTime(task?.created_at)
    const completedAt = parseTaskTime(task?.completed_at)
    if (['success', 'completed', 'failed', 'timeout', 'cancelled'].includes(status)) {
      if (Number.isFinite(createdAt) && Number.isFinite(completedAt) && completedAt >= createdAt) {
        generationElapsedMs.value = completedAt - createdAt
      }
    } else {
      startGenerationTimer(Number.isFinite(createdAt) ? createdAt : Date.now())
    }
    connectWebSocket(currentTaskId.value)
    startTaskPolling(currentTaskId.value)
    return
  }
  const saved = restoreSession()
  if (saved) applySession(saved)
  if (generating.value && currentTaskId.value) {
    startGenerationTimer(generationStartedAt.value)
    taskFeedback.reset()
    taskFeedback.start({
      status: 'running',
      step: progressState.value?.step || '正在恢复 PPT 生成进度',
      progress: generationPercent.value,
    })
    connectWebSocket(currentTaskId.value)
    startTaskPolling(currentTaskId.value)
    return
  }
  if (outlineDrafting.value && canGenerate.value) {
    handleGenerate({ resume: true })
  }
})

onUnmounted(() => {
  outlineRequestId += 1
  outlineAbort?.abort()
  if (outlineTimeoutTimer !== null) {
    clearTimeout(outlineTimeoutTimer)
    outlineTimeoutTimer = null
  }
  stopOutlineStages()
  stopTaskPolling()
  stopGenerationTimer()
  closeWebSocket()
  clearUndoDelete()
})
</script>

<style scoped>
.ppt-generate-page {
  flex: 1;
  min-height: 0;
  height: 100%;
  background: var(--bg-primary);
  display: flex;
  flex-direction: column;
  color: var(--text-primary);
}

.page-header {
  display: flex;
  align-items: center;
  gap: 16px;
  min-height: 64px;
  padding: 12px 24px;
  background: var(--surface-app);
  border-bottom: 1px solid var(--border-color);
}

.back-btn {
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 6px 12px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-tertiary);
  color: var(--text-primary);
  cursor: pointer;
  flex-shrink: 0;
  white-space: nowrap;
}

.back-btn svg {
  width: 16px;
  height: 16px;
  flex-shrink: 0;
}

.header-title {
  display: flex;
  align-items: center;
  gap: 12px;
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

.title-icon svg { width: 24px; height: 24px; }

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

.header-actions { margin-left: auto; display: flex; align-items: center; gap: 10px; flex-shrink: 0; }
.header-hint { font-size: 13px; color: var(--text-secondary); }

.page-content {
  flex: 1;
  display: flex;
  overflow: hidden;
  min-height: 0;
}

.config-panel {
  width: min(340px, 30vw);
  min-width: 280px;
  background: var(--bg-secondary);
  border-right: 1px solid var(--border-color);
  padding: 24px;
  display: flex;
  flex-direction: column;
  gap: 20px;
  overflow: hidden;
}

.config-scroll {
  flex: 1;
  min-height: 0;
  overflow-y: auto;
  display: flex;
  flex-direction: column;
  gap: 20px;
  padding-bottom: 12px;
}

.config-footer {
  flex-shrink: 0;
  display: flex;
  flex-direction: column;
  gap: 12px;
  padding-top: 12px;
  border-top: 1px solid var(--border-color);
  background: var(--bg-secondary);
  overflow-y: auto;
  max-height: 46vh;
}

.outline-inline-status {
  display: flex;
  justify-content: space-between;
  gap: 8px;
  margin: 0;
  padding: 8px 10px;
  border-radius: var(--radius-control);
  background: var(--bg-primary);
  color: var(--text-secondary);
  font-size: 12px;
}

.outline-inline-status span:first-child {
  color: var(--text-primary);
  font-weight: 600;
}

.config-footer .quality-mode-panel {
  padding: 0;
  border: none;
  background: transparent;
}

.form-group { display: flex; flex-direction: column; gap: 8px; }
.form-group label { font-size: 14px; font-weight: 500; }
.required { color: #ef4444; }

.form-group textarea {
  padding: 10px 12px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-tertiary);
  color: var(--text-primary);
  font-size: 14px;
  resize: vertical;
  font-family: inherit;
}

.char-count { text-align: right; font-size: 12px; color: var(--text-tertiary); }
.char-count.is-over-limit { color: var(--danger); font-weight: 600; }
.char-warning { margin: -2px 0 0; text-align: right; font-size: 12px; color: var(--danger); }

.template-grid {
  display: grid;
  grid-template-columns: 1fr;
  gap: 8px;
  max-height: 320px;
  overflow-y: auto;
  padding-right: 4px;
}

.template-card {
  position: relative;
  display: grid;
  grid-template-columns: 96px minmax(0, 1fr);
  align-items: stretch;
  height: auto;
  min-height: 76px;
  padding: 0;
  min-width: 0;
  color: var(--text-primary);
  background: var(--bg-tertiary);
  font: inherit;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-card);
  overflow: hidden;
  cursor: pointer;
  transition: all var(--motion-fast);
}

.template-card:hover { border-color: var(--color-primary); }
.template-card.selected { border-color: var(--color-primary); box-shadow: none; }
.template-card.selected::after {
  content: '✓';
  position: absolute;
  top: 6px;
  right: 6px;
  z-index: 2;
  display: flex;
  align-items: center;
  justify-content: center;
  width: 20px;
  height: 20px;
  border-radius: 50%;
  background: #ffffff;
  color: var(--color-primary-600);
  font-size: 13px;
  font-weight: 700;
  box-shadow: var(--shadow-sm);
}
.template-card:disabled { cursor: default; }
.template-auto { display: flex; width: 100%; padding: 10px 12px; }
.template-description, .template-hint, .template-result { font-size: 12px; line-height: 1.5; overflow-wrap: break-word; }
.template-description {
  margin: 2px 0 0;
  text-align: left;
  overflow-wrap: break-word;
  display: -webkit-box;
  -webkit-line-clamp: 1;
  -webkit-box-orient: vertical;
  overflow: hidden;
}
.template-scene {
  margin-top: 0;
  color: var(--text-secondary);
  display: -webkit-box;
  -webkit-line-clamp: 1;
  -webkit-box-orient: vertical;
  overflow: hidden;
}
.template-result { margin-top: 12px; padding: 10px; border: 1px solid var(--border-color); border-radius: var(--radius-control); }

.template-preview {
  position: relative;
  width: 100%;
  height: auto;
  align-self: center;
  aspect-ratio: 16 / 9;
  display: flex;
  align-items: center;
  justify-content: center;
  overflow: hidden;
  border-radius: 0;
}

.template-preview::before {
  content: '';
  position: absolute;
  inset: 0;
  background: linear-gradient(135deg, rgba(255, 255, 255, 0.22), transparent 55%);
}

.template-preview img { width: 100%; height: 100%; object-fit: cover; }
.template-preview svg { width: 24px; height: 24px; color: rgba(255,255,255,0.9); }

.template-copy {
  display: flex;
  flex-direction: column;
  justify-content: center;
  min-width: 0;
  padding: 8px 12px;
}

.template-name {
  padding: 0;
  font-size: var(--font-body-size);
  line-height: 20px;
  font-weight: 600;
  text-align: left;
  background: transparent;
}

.advanced-options {
  background: var(--bg-tertiary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  padding: 12px;
}

.option-item { margin-bottom: 10px; }
.option-item:last-child { margin-bottom: 0; }

.option-label {
  display: flex;
  justify-content: space-between;
  align-items: center;
  font-size: 14px;
  color: var(--text-primary);
  cursor: pointer;
}

.option-select {
  padding: 4px 8px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  font-size: 13px;
  background: var(--bg-primary);
  color: var(--text-primary);
}

.option-checkbox {
  width: 16px;
  height: 16px;
  margin-right: 8px;
  cursor: pointer;
  accent-color: var(--color-primary);
}

.option-hint {
  margin: 6px 0 0;
  font-size: 12px;
  color: var(--text-secondary);
  line-height: 1.4;
}

.outline-review-panel,
.quality-mode-panel {
  display: flex;
  flex-direction: column;
  gap: 12px;
  padding: 14px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-card);
  background: var(--bg-tertiary);
}

.workflow-heading,
.workflow-heading-actions,
.outline-slide-actions {
  display: flex;
  align-items: center;
}

.workflow-heading {
  justify-content: space-between;
  gap: 12px;
  flex-wrap: wrap;
  font-size: 14px;
  font-weight: 600;
}

.workflow-heading-actions,
.outline-slide-actions {
  gap: 6px;
}

.workflow-version,
.outline-total {
  color: var(--text-secondary);
  font-size: 12px;
}

.outline-add-btn,
.outline-add-block,
.outline-slide-actions button {
  padding: 5px 8px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-secondary);
  color: var(--text-primary);
  font-size: 12px;
  cursor: pointer;
}

.outline-add-btn:disabled,
.outline-add-block:disabled,
.outline-slide-actions button:disabled {
  opacity: 0.4;
  cursor: not-allowed;
}

.outline-slide-editor {
  display: grid;
  grid-template-columns: 24px minmax(0, 1fr);
  gap: 8px;
  padding: 10px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-secondary);
}

.preview-panel .outline-review-panel {
  min-height: 100%;
  background: transparent;
  border: none;
  padding: 0;
  width: 100%;
  max-width: 760px;
  margin-inline: auto;
}

.outline-count-notice {
  margin: 0 0 12px;
  padding: 8px 12px;
  font-size: 12px;
  line-height: 1.6;
  color: var(--text-secondary);
  background: rgba(59, 130, 246, 0.08);
  border: 1px solid rgba(59, 130, 246, 0.25);
  border-radius: var(--radius-control);
}

.outline-board {
  display: grid;
  grid-template-columns: minmax(0, 1fr);
  gap: 16px;
  max-width: 760px;
  padding-bottom: 72px;
}

.outline-review-actions {
  position: sticky;
  bottom: 0;
  z-index: 4;
  max-width: 760px;
  padding: 12px 0 4px;
  background: linear-gradient(180deg, transparent, var(--bg-primary) 24%);
}

.outline-approve-btn,
.outline-generate-btn {
  width: 100%;
  min-width: 0;
}

.preview-panel .outline-review-panel .workflow-heading {
  position: sticky;
  top: 0;
  z-index: 4;
  padding-bottom: 8px;
  background: var(--bg-primary);
}

.outline-drafting,
.generation-live {
  display: flex;
  flex-direction: column;
  gap: 18px;
  max-width: 760px;
  margin-inline: auto;
}

.outline-drafting h3 {
  margin: 0;
  font-size: 20px;
}

.outline-cancel-drafting {
  align-self: flex-start;
  padding: 7px 14px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-secondary);
  color: var(--text-primary);
  font-size: 13px;
  cursor: pointer;
}

.outline-cancel-drafting:hover {
  border-color: var(--color-primary);
  color: var(--color-primary);
}

.stage-list,
.generation-slide-list {
  list-style: none;
  margin: 0;
  padding: 0;
  display: flex;
  flex-direction: column;
  gap: 8px;
}

.stage-list li,
.generation-slide-list li {
  display: flex;
  align-items: center;
  gap: 10px;
  padding: 10px 12px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-secondary);
  color: var(--text-secondary);
}

.stage-list li.current,
.generation-slide-list li.current {
  border-color: var(--color-primary);
  color: var(--text-primary);
  box-shadow: none;
}

.stage-list li.done,
.generation-slide-list li.done {
  color: var(--text-primary);
  opacity: 0.75;
}

.generation-slide-list li span {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 24px;
  height: 24px;
  border-radius: 50%;
  background: var(--bg-tertiary);
  font-size: 12px;
  font-weight: 700;
}

.outline-index {
  display: flex;
  align-items: center;
  justify-content: center;
  width: 24px;
  height: 24px;
  border-radius: 50%;
  background: var(--color-primary);
  color: white;
  font-size: 12px;
  font-weight: 700;
}

.outline-fields {
  display: grid;
  gap: 7px;
  min-width: 0;
}

.outline-fields input,
.outline-fields select,
.outline-fields textarea {
  width: 100%;
  box-sizing: border-box;
  padding: 8px 9px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-primary);
  color: var(--text-primary);
  font: inherit;
}

.outline-content-input {
  min-height: 4.8em;
  resize: vertical;
  line-height: 1.45;
  overflow-wrap: break-word;
}

.outline-slide-actions {
  grid-column: 2;
  justify-content: flex-end;
}

.outline-remove {
  color: #dc2626 !important;
}

.outline-validation {
  color: #b91c1c;
  font-size: 12px;
  line-height: 1.4;
}

.quality-mode-option {
  display: flex;
  align-items: flex-start;
  gap: 8px;
  padding: 10px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-secondary);
}

.quality-mode-option span {
  display: flex;
  flex-direction: column;
  gap: 3px;
}

.quality-mode-option small {
  color: var(--text-secondary);
}

.quality-mode-hint {
  margin: 0;
  color: var(--text-secondary);
  font-size: 12px;
  line-height: 1.5;
}

.generate-btn {
  padding: 12px;
  border: none;
  border-radius: var(--radius-control);
  background: linear-gradient(135deg, var(--color-primary) 0%, #3b82f6 100%);
  color: white;
  font-size: 15px;
  font-weight: 600;
  cursor: pointer;
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 8px;
  transition: all var(--motion-fast);
}

.generate-btn:hover:not(:disabled) { background: color-mix(in srgb, var(--color-primary) 88%, #000); }
.generate-btn:disabled { background: var(--border-color); cursor: not-allowed; }

.loading-spinner {
  width: 16px;
  height: 16px;
  border: 2px solid currentColor;
  border-top-color: transparent;
  border-radius: 50%;
  animation: spin 1s linear infinite;
}

@keyframes spin { to { transform: rotate(360deg); } }

.progress-section {
  padding: 14px;
  background: var(--bg-tertiary);
  border-radius: var(--radius-control);
  border: 1px solid var(--border-color);
}

.progress-header { display: flex; justify-content: space-between; align-items: center; margin-bottom: 10px; }
.progress-title { font-size: 13px; font-weight: 600; }
.progress-percentage { font-size: 16px; font-weight: 700; color: var(--color-primary); }

.progress-bar { height: 6px; background: var(--bg-primary); border-radius: var(--radius-control); overflow: hidden; margin-bottom: 8px; }
.progress-fill { height: 100%; background: linear-gradient(90deg, var(--color-primary), #3b82f6); border-radius: var(--radius-control); transition: width 200ms ease; }
.progress-bar.indeterminate .progress-fill {
  width: 35%;
  animation: progress-indeterminate 1.4s ease-in-out infinite;
}
@keyframes progress-indeterminate {
  0% { transform: translateX(-100%); }
  100% { transform: translateX(320%); }
}
.progress-step { font-size: 12px; font-weight: 600; color: var(--color-primary); margin-bottom: 2px; }
.progress-message { font-size: 12px; color: var(--text-secondary); }
.progress-elapsed { font-size: 12px; color: var(--text-secondary); margin-top: 4px; font-variant-numeric: tabular-nums; }
.progress-hint { font-size: 12px; color: var(--text-secondary); margin: 0; line-height: 1.5; }

.preview-panel {
  flex: 1;
  padding: 24px;
  overflow-y: auto;
  background: var(--bg-primary);
}

.preview-placeholder {
  height: 100%;
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  color: var(--text-secondary);
  gap: 16px;
}

.preview-placeholder-card {
  width: min(420px, 100%);
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 12px;
  padding: 32px 28px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-card);
  background: var(--bg-secondary);
  box-shadow: var(--shadow-sm);
  text-align: center;
}

.preview-placeholder-card > svg { width: 96px; height: 96px; opacity: 0.6; color: var(--color-primary); }
.preview-placeholder-card h3 { margin: 0; font-size: 20px; color: var(--text-primary); }
.preview-placeholder-card p { margin: 0; max-width: 32em; font-size: 14px; line-height: 1.6; color: var(--text-secondary); }
.preview-steps {
  display: flex;
  flex-wrap: wrap;
  justify-content: center;
  gap: 8px;
  margin: 4px 0 0;
  padding: 0;
  list-style: none;
}
.preview-steps li {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 6px 10px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-pill);
  background: var(--bg-primary);
  font-size: 12px;
  color: var(--text-secondary);
}
.preview-steps li span {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 18px;
  height: 18px;
  border-radius: 50%;
  background: var(--color-primary-100);
  color: var(--color-primary-700);
  font-weight: 700;
}

.loading-container, .success-container {
  height: 100%;
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  gap: 16px;
}

.spinner-ring {
  width: 40px;
  height: 40px;
  border: 4px solid var(--border-color);
  border-top: 4px solid var(--color-primary);
  border-radius: 50%;
  animation: spin 1s linear infinite;
}

.success-container a { color: var(--color-primary); text-decoration: underline; }
.generation-source-note { max-width: 460px; margin: 0 auto 16px; color: var(--text-secondary); font-size: 13px; line-height: 1.6; }

.slides-preview {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(300px, 1fr));
  gap: 16px;
}

.slide-card {
  background: var(--bg-secondary);
  padding: 16px;
  border-radius: var(--radius-control);
  border: 1px solid var(--border-color);
}

.slide-header { display: flex; justify-content: space-between; margin-bottom: 8px; }
.slide-number { font-size: 12px; color: var(--text-secondary); }
.slide-type { font-size: 12px; color: var(--color-primary); }
.slide-card h3 { font-size: 16px; margin-bottom: 8px; }
.slide-card ul { list-style-position: inside; font-size: 14px; color: var(--text-secondary); }

/* 修改面板样式 */
.success-actions {
  display: flex;
  gap: 12px;
  flex-wrap: wrap;
  justify-content: center;
}

.download-link {
  padding: 10px 20px;
  background: linear-gradient(135deg, var(--color-primary) 0%, #3b82f6 100%);
  color: white;
  border-radius: var(--radius-control);
  text-decoration: none;
  font-size: 14px;
  font-weight: 500;
  transition: all var(--motion-fast);
}

.download-link:hover {
  background: color-mix(in srgb, var(--color-primary) 88%, #000);
}

.preview-btn, .modify-btn {
  padding: 10px 20px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-secondary);
  color: var(--text-primary);
  font-size: 14px;
  font-weight: 500;
  cursor: pointer;
  transition: all var(--motion-fast);
}

.preview-btn:hover, .modify-btn:hover {
  background: var(--hover-bg);
  border-color: var(--color-primary);
}

.modify-btn {
  background: var(--bg-tertiary);
  border-color: var(--color-primary);
  color: var(--color-primary);
}

/* 文件上传区域 */
.optional { color: var(--text-tertiary); font-weight: 400; }

.file-upload-area {
  border: 2px dashed var(--border-color);
  border-radius: var(--radius-control);
  padding: 20px;
  text-align: center;
  cursor: pointer;
  transition: all var(--motion-fast);
  background: var(--bg-tertiary);
}

.file-upload-area:hover { border-color: var(--color-primary); background: var(--bg-primary); }
.file-upload-area.has-file { border-style: solid; border-color: var(--color-primary); }

.upload-placeholder {
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 8px;
  color: var(--text-secondary);
}

.upload-placeholder svg { opacity: 0.5; }
.upload-placeholder p { font-size: 14px; margin: 0; }
.upload-hint { font-size: 12px; color: var(--text-tertiary); }
.file-mode-hint { margin: 6px 0 0; color: var(--color-primary); }

.file-info {
  display: flex;
  align-items: center;
  gap: 12px;
  padding: 4px 0;
}

.file-info svg { color: var(--color-primary); flex-shrink: 0; }
.file-details { flex: 1; text-align: left; }
.file-name { display: block; font-size: 14px; font-weight: 500; color: var(--text-primary); }
.file-size { font-size: 12px; color: var(--text-tertiary); }

.remove-file {
  padding: 4px;
  border: none;
  background: none;
  color: var(--text-tertiary);
  cursor: pointer;
  border-radius: var(--radius-control);
}

.remove-file:hover { color: #ef4444; background: rgba(239,68,68,0.1); }

/* 取消按钮 */
.cancel-btn {
  background: linear-gradient(135deg, #ef4444 0%, #dc2626 100%) !important;
}

/* PDF 下载按钮 */
.pdf-link {
  background: linear-gradient(135deg, #059669 0%, #047857 100%) !important;
}

/* 头部按钮 */
.header-btn {
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 6px 12px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-tertiary);
  color: var(--text-primary);
  font-size: 13px;
  cursor: pointer;
  transition: all var(--motion-fast);
}

.header-btn:hover { border-color: var(--color-primary); }

/* 历史记录面板 */
.history-panel-overlay {
  position: fixed;
  top: 0;
  left: 0;
  right: 0;
  bottom: 0;
  background: rgba(0,0,0,0.5);
  z-index: 1000;
  display: flex;
  justify-content: flex-end;
}

.history-panel {
  width: 400px;
  height: 100%;
  background: var(--bg-secondary);
  display: flex;
  flex-direction: column;
  box-shadow: var(--shadow-md);
}

.history-panel-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  padding: 16px 20px;
  border-bottom: 1px solid var(--border-color);
}

.history-panel-header h3 { margin: 0; font-size: 16px; }

.history-heading {
  display: flex;
  flex-direction: column;
  gap: 3px;
}

.history-count {
  font-size: 12px;
  color: var(--text-tertiary);
}

.history-header-actions {
  display: flex;
  align-items: center;
  gap: 8px;
}

.history-refresh-btn {
  padding: 5px 10px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-primary);
  color: var(--text-secondary);
  font-size: 12px;
  cursor: pointer;
}

.history-refresh-btn:hover:not(:disabled) {
  border-color: var(--color-primary);
  color: var(--color-primary);
}

.history-refresh-btn:disabled {
  opacity: 0.55;
  cursor: not-allowed;
}

.history-undo-bar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  margin: 12px 16px 0;
  padding: 9px 12px;
  font-size: 13px;
  color: var(--text-secondary);
  background: var(--bg-primary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
}

.history-undo-bar button {
  padding: 0;
  font-size: 13px;
  font-weight: 600;
  color: var(--color-primary);
  background: transparent;
  border: 0;
  cursor: pointer;
}

.close-btn {
  padding: 4px;
  border: none;
  background: none;
  color: var(--text-secondary);
  cursor: pointer;
  border-radius: var(--radius-control);
}

.close-btn:hover { background: var(--bg-tertiary); }

.history-panel-body {
  flex: 1;
  overflow-y: auto;
  padding: 16px;
}

.history-loading, .history-empty {
  text-align: center;
  padding: 40px 0;
  color: var(--text-tertiary);
}

.history-list { display: flex; flex-direction: column; gap: 12px; }

.history-load-more {
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 6px;
  padding: 8px 0 16px;
  color: var(--text-tertiary);
  font-size: 12px;
}

.history-load-more-btn {
  min-width: 120px;
  padding: 8px 16px;
}

.history-more-error {
  margin: 0;
  color: #ef4444;
  font-size: 12px;
}

.history-list-end {
  margin: 4px 0 0;
  padding: 12px 0 4px;
  color: var(--text-tertiary);
  font-size: 12px;
  text-align: center;
}

.history-card {
  padding: 14px;
  background: var(--bg-tertiary);
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
}

.history-card-header {
  display: flex;
  justify-content: space-between;
  align-items: flex-start;
  gap: 8px;
  flex-wrap: wrap;
  margin-bottom: 8px;
}

.history-card-title {
  font-size: 14px;
  font-weight: 500;
  color: var(--text-primary);
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  min-width: 0;
  max-width: min(260px, 62%);
}

.history-card-time { flex-shrink: 0; margin-left: auto; font-size: 12px; color: var(--text-tertiary); }

.history-card-meta {
  display: flex;
  gap: 12px;
  font-size: 12px;
  color: var(--text-secondary);
  margin-bottom: 10px;
}

.history-card-actions {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
}

.history-action-btn {
  padding: 4px 10px;
  border: 1px solid var(--border-color);
  border-radius: var(--radius-control);
  background: var(--bg-primary);
  color: var(--text-primary);
  font-size: 12px;
  cursor: pointer;
  text-decoration: none;
  transition: all var(--motion-fast);
}

.history-action-btn:hover { border-color: var(--color-primary); }
.history-action-btn.delete { color: #ef4444; border-color: #fca5a5; }
.history-action-btn.delete:hover { background: rgba(239,68,68,0.1); }
 .history-action-btn:disabled { opacity: 0.45; cursor: not-allowed; }
button:focus-visible, textarea:focus-visible, input:focus-visible, select:focus-visible { outline: 2px solid var(--focus-ring-color); outline-offset: 2px; }
.file-details { min-width: 0; }
.file-name { overflow-wrap: anywhere; }
@media (max-width: 900px) {
  .page-header { padding: 14px 16px; flex-wrap: wrap; }
  .header-hint { display: none; }
  .page-content { display: flex; flex-direction: column; overflow: auto; }
  .config-panel { flex: 0 0 auto; width: 100%; min-width: 0; border-right: 0; border-bottom: 1px solid var(--border-color); padding: 20px 16px; overflow: visible; }
  .config-scroll { overflow: visible; min-height: auto; }
  /* 纵向堆叠时预览面板让出自然高度；否则会被左侧表单挤成 0 高，成功卡片和「修改 PPT」按钮落到视口外。 */
  .preview-panel { flex: 0 0 auto; min-height: 420px; overflow: visible; }
  .loading-container, .success-container { height: auto; min-height: 320px; }
  .result-panel { min-height: 420px; padding: 20px 16px; }
  .template-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); }
}
@media (max-width: 480px) {
  .page-header { flex-wrap: nowrap; gap: 12px; }
  .title-sub { display: none; }
  .template-grid { grid-template-columns: 1fr; }
  .workflow-heading { align-items: flex-start; flex-direction: column; }
  .workflow-heading-actions, .outline-slide-actions { flex-wrap: wrap; }
  .history-panel { width: min(400px, 100vw); }
}
</style>
