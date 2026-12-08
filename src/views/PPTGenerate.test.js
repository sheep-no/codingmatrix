import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

enableAutoUnmount(afterEach)
afterEach(() => vi.unstubAllGlobals())

const { push, uploadFile, createOutline, updateOutline, approveOutline, generateFromOutline, getOutline, route } = vi.hoisted(() => ({
  route: { query: {} },
  push: vi.fn(),
  uploadFile: vi.fn(),
  createOutline: vi.fn(),
  updateOutline: vi.fn(),
  approveOutline: vi.fn(),
  generateFromOutline: vi.fn(),
  getOutline: vi.fn(),
}))

vi.mock('vue-router', () => ({
  useRouter: () => ({ push, go: vi.fn() }),
  useRoute: () => route,
}))

vi.mock('@/stores/apikey', () => ({
  useApiKeyStore: () => ({ hasSiliconflowKey: true, siliconflowKey: { token: 'test-token' } }),
}))

vi.mock('@/utils/tokenManager', () => ({
  useTokenManager: () => ({ getToken: () => 'test-token' }),
}))

vi.mock('@/utils/api/index', () => ({
  api: {
    uploadFile,
    getTask: vi.fn().mockResolvedValue(null),
    ppt: {
      createOutline,
      updateOutline,
      approveOutline,
      generateFromOutline,
      getOutline,
      getTemplates: vi.fn().mockResolvedValue({ templates: [] }),
      getHistory: vi.fn().mockResolvedValue({ records: [] }),
      getPPTSlides: vi.fn().mockResolvedValue(null),
      deleteHistory: vi.fn().mockResolvedValue({ success: true }),
      restoreHistory: vi.fn().mockResolvedValue({ success: true }),
    },
  },
}))

vi.mock('element-plus', () => ({
  ElMessage: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), info: vi.fn() },
  ElMessageBox: { confirm: vi.fn().mockResolvedValue() },
}))

import PPTGenerate from './PPTGenerate.vue'
import { api } from '@/utils/api/index'
import { ElMessage, ElMessageBox } from 'element-plus'

const validSlides = [
  {
    id: 'slide-1',
    position: 0,
    slide_type: 'key_points',
    narrative_role: 'opportunity_map',
    title: '机会判断',
    key_message: '市场窗口已经打开',
    content_blocks: [{ type: 'text', content: '需求正在加速增长', metadata: {} }],
  },
  {
    id: 'slide-2',
    position: 1,
    slide_type: 'comparison',
    narrative_role: 'strategic_choice',
    title: '策略选择',
    key_message: '优先进入核心市场',
    content_blocks: [{ type: 'text', content: '集中资源验证关键假设', metadata: {} }],
  },
]

async function openOutline(wrapper, slides = validSlides) {
  createOutline.mockResolvedValue({ id: 'outline-1', version: 1, slides })
  await wrapper.find('.form-group textarea').setValue('测试主题')
  await wrapper.find('.generate-btn').trigger('click')
  await flushPromises()
}

describe('PPTGenerate workflow', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.stubGlobal('WebSocket', vi.fn(function () { return { close: vi.fn() } }))
    route.query = {}
    api.ppt.getTemplates.mockResolvedValue({ templates: [] })
    api.ppt.getHistory.mockResolvedValue({ records: [] })
    api.ppt.getPPTSlides.mockResolvedValue(null)
    ElMessageBox.confirm.mockResolvedValue()
    sessionStorage.clear()
  })

  it('submits auto and displays the canonical selection and scenario recommendations', async () => {
    api.ppt.getTemplates.mockImplementation(async (category, options) => options ? {
      scenario: 'business', templates: ['business_report', 'minimal'],
    } : { templates: [{ id: 'business_report', name: 'Business', name_zh: '商务报告', description: '用于经营复盘', scenarios: ['business'], primary_color: '#123456' }] })
    createOutline.mockResolvedValue({ id: 'auto-outline', template_id: 'business_report', scenario: 'business', slides: validSlides })
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    expect(wrapper.text()).toContain('用于经营复盘')
    expect(wrapper.text()).toContain('场景：商务汇报')
    expect(wrapper.text()).toContain('按主题推荐')
    await wrapper.find('.template-auto').trigger('click')
    await wrapper.find('.form-group textarea').setValue('季度经营汇报')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()
    expect(createOutline).toHaveBeenCalledWith(expect.objectContaining({ template_id: 'auto' }), expect.objectContaining({ onEvent: expect.any(Function) }))
    expect(wrapper.find('.template-result').text()).toContain('自动选择结果：商务报告')
    expect(wrapper.find('.template-result').text()).toContain('推荐模板：商务报告、minimal')
    expect(api.ppt.getTemplates).toHaveBeenLastCalledWith(null, { topic: '季度经营汇报', scenario: 'business' })
    expect(wrapper.find('.template-grid').exists()).toBe(false)
    wrapper.unmount()
  })

  it('preserves manual alias selection and retries recommendations without recreating the outline', async () => {
    createOutline.mockResolvedValue({ id: 'manual-outline', template_id: 'business_report', scenario: 'business', slides: validSlides })
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    await wrapper.findAll('.template-grid .template-card')[1].trigger('click')
    await wrapper.find('.form-group textarea').setValue('手动模板')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()
    expect(createOutline).toHaveBeenCalledWith(expect.objectContaining({ template_id: 'business' }), expect.objectContaining({ onEvent: expect.any(Function) }))
    expect(wrapper.find('.template-result').text()).toContain('已采用模板：business_report')
    expect(wrapper.text()).toContain('推荐信息暂不可用')
    api.ppt.getTemplates.mockResolvedValueOnce({ scenario: 'business', templates: ['business_report'] })
    await wrapper.find('.template-result button').trigger('click')
    await flushPromises()
    expect(wrapper.find('.template-result').text()).toContain('推荐模板：business_report')
    expect(createOutline).toHaveBeenCalledTimes(1)
    wrapper.unmount()
  })

  it('keeps auto available when the template registry fails and allows reloading', async () => {
    api.ppt.getTemplates.mockRejectedValueOnce(new Error('unavailable'))
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    expect(wrapper.text()).toContain('当前显示备用配色')
    expect(wrapper.find('.template-auto').exists()).toBe(true)
    api.ppt.getTemplates.mockResolvedValueOnce({ templates: [{ id: 'education', name_zh: '教育培训', description: '课程教学', scenarios: ['education'] }] })
    await wrapper.find('.template-hint button').trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('课程教学')
    expect(wrapper.text()).not.toContain('当前显示备用配色')
    wrapper.unmount()
  })

  it('resumes the exported task from the route without creating another task', async () => {
    route.query = { task_id: 'revised-task' }
    const socket = { close: vi.fn() }
    const WebSocketMock = vi.fn(function () { return socket })
    vi.stubGlobal('WebSocket', WebSocketMock)
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    expect(WebSocketMock).toHaveBeenCalledWith(expect.stringContaining('/api/v1/ws/ppt/revised-task?'))
    expect(generateFromOutline).not.toHaveBeenCalled()
    socket.onmessage({ data: JSON.stringify({
      type: 'completed', progress: 1, step: 'completed', result: { ppt_id: 'revised-task' },
    }) })
    await flushPromises()
    expect(wrapper.text()).toContain('生成成功！')
    expect(wrapper.find('.preview-placeholder').exists()).toBe(false)
    await wrapper.find('.preview-btn').trigger('click')
    expect(push).toHaveBeenCalledWith('/ppt-preview/revised-task')
    wrapper.unmount()
    vi.unstubAllGlobals()
  })

  it('edits, adds, reorders and removes outline slides before approval', async () => {
    updateOutline.mockImplementation(async (id, payload) => ({ id, slides: payload.slides }))
    approveOutline.mockImplementation(async id => ({ id, version: 1, slides: updateOutline.mock.calls[0][1].slides }))
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await openOutline(wrapper)

    await wrapper.findAll('.outline-title-input')[0].setValue('更新后的机会判断')
    await wrapper.find('.outline-add-btn').trigger('click')
    let editors = wrapper.findAll('.outline-slide-editor')
    expect(editors).toHaveLength(3)
    expect(wrapper.text()).toContain('总页数 4（含封面）')

    await editors[2].find('.outline-title-input').setValue('新增页面')
    await editors[2].find('.outline-message-input').setValue('新增页面核心结论')
    await editors[2].find('.outline-content-input').setValue('新增页面内容')
    await editors[2].find('.outline-move-up').trigger('click')

    editors = wrapper.findAll('.outline-slide-editor')
    expect(editors[1].find('.outline-title-input').element.value).toBe('新增页面')
    await editors[2].find('.outline-remove').trigger('click')
    expect(wrapper.findAll('.outline-slide-editor')).toHaveLength(2)
    expect(wrapper.text()).toContain('总页数 3（含封面）')

    await wrapper.find('.outline-approve-btn').trigger('click')
    await flushPromises()

    expect(updateOutline).toHaveBeenCalledWith('outline-1', {
      slides: expect.arrayContaining([
        expect.objectContaining({ position: 0, title: '更新后的机会判断' }),
        expect.objectContaining({ position: 1, title: '新增页面' }),
      ]),
    })
    expect(updateOutline.mock.calls[0][1].slides.map(slide => slide.title)).toEqual([
      '更新后的机会判断',
      '新增页面',
    ])
    expect(approveOutline).toHaveBeenCalledWith('outline-1')
  })

  it('offers only canonical slide types in the outline type selector', async () => {
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await openOutline(wrapper)

    // 与后端 app/utils/pptx/semantic_renderer.py::SLIDE_TYPES 保持一致
    const canonicalTypes = [
      'cover', 'agenda', 'section', 'key_points', 'image_text', 'data',
      'comparison', 'timeline', 'process', 'summary', 'closing',
    ]
    const options = wrapper.find('.outline-type-select').findAll('option')
    expect(options.length).toBeGreaterThan(0)
    options.forEach(option => {
      expect(canonicalTypes).toContain(option.element.value)
    })
    expect(options.map(option => option.element.value)).toContain('data')
    wrapper.unmount()
  })

  it('keeps outline approval disabled until every slide has required content', async () => {
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await openOutline(wrapper, [{
        id: 'slide-1',
        position: 0,
        title: '页面标题',
        key_message: '',
        content_blocks: [{ content: '页面内容' }],
      }])

    expect(wrapper.text()).toContain('第 2 步：审阅大纲')
    expect(wrapper.text()).toContain('请填写页面核心结论')
    const approveButton = wrapper.find('.outline-approve-btn')
    expect(approveButton.attributes('disabled')).toBeDefined()
    expect(wrapper.find('.outline-review-actions .outline-approve-btn').exists()).toBe(true)
  })

  it('uploads material before creating its versioned outline', async () => {
    uploadFile.mockResolvedValue({ id: 42, filename: 'brief.txt' })
    createOutline.mockResolvedValue({ id: 'outline-material', version: 1, slides: validSlides })
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    const file = new File(['客户续约率达到 92%'], 'brief.txt', { type: 'text/plain' })
    const input = wrapper.find('input[type="file"]')
    Object.defineProperty(input.element, 'files', { value: [file] })
    await input.trigger('change')
    expect(wrapper.text()).toContain('将根据上传文件生成大纲，可先审阅再生成')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()

    expect(uploadFile).toHaveBeenCalledWith(file)
    expect(createOutline).toHaveBeenCalledWith(expect.objectContaining({
      material_file_ids: [42],
      api_key_token: 'test-token',
    }), expect.objectContaining({ onEvent: expect.any(Function) }))
    expect(createOutline.mock.calls[0][0].num_slides).toBeUndefined()
    expect(wrapper.text()).toContain('页数')
    expect(wrapper.text()).toContain('自动（按主题决定）')
    expect(wrapper.find('.preview-panel .outline-review-panel').exists()).toBe(true)
    expect(wrapper.find('.config-panel .outline-review-panel').exists()).toBe(false)
  })

  it('shows elapsed time while the outline request is still running', async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date('2026-01-01T00:00:00Z'))
    let resolveOutline
    createOutline.mockReturnValue(new Promise(resolve => {
      resolveOutline = resolve
    }))
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await wrapper.find('.form-group textarea').setValue('大纲计时')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()

    expect(wrapper.find('.outline-drafting').exists()).toBe(true)
    expect(wrapper.text()).toContain('已用时 0:00')
    vi.advanceTimersByTime(65000)
    await wrapper.vm.$nextTick()
    expect(wrapper.text()).toContain('已用时 1:05')
    expect(wrapper.find('.outline-inline-status').text()).toContain('整理可编辑大纲')
    expect(wrapper.find('.outline-inline-status').text()).toContain('已用时 1:05')
    expect(wrapper.find('.progress-hint').text()).toContain('正在深度生成完整大纲')

    resolveOutline({ id: 'outline-1', version: 1, slides: validSlides })
    await flushPromises()
    vi.useRealTimers()
    wrapper.unmount()
  })

  it('lets the user cancel a long-running file outline request', async () => {
    createOutline.mockImplementation(() => new Promise(() => {}))
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    const file = new File(['很长的资料'], 'long-brief.md', { type: 'text/markdown' })
    const input = wrapper.find('input[type="file"]')
    Object.defineProperty(input.element, 'files', { value: [file] })
    await input.trigger('change')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()

    expect(wrapper.find('.outline-drafting').text()).toContain('文件模式通常需要 1-3 分钟')
    const cancelButton = wrapper.find('.outline-cancel-drafting')
    expect(cancelButton.exists()).toBe(true)
    await cancelButton.trigger('click')
    await flushPromises()

    expect(wrapper.find('.outline-drafting').exists()).toBe(false)
    expect(wrapper.find('.generate-btn').exists()).toBe(true)
    expect(ElMessage.info).toHaveBeenCalledWith('已取消大纲生成')
    wrapper.unmount()
  })

  it('generates from the approved outline version', async () => {
    updateOutline.mockImplementation(async (id, payload) => ({ id, version: 2, slides: payload.slides }))
    approveOutline.mockImplementation(async id => ({ id, version: 2, slides: validSlides }))
    generateFromOutline.mockResolvedValue({ task_id: 'task-1' })
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await wrapper.findAll('.option-select')[1].setValue('markdown')
    for (const checkbox of wrapper.findAll('.option-checkbox')) await checkbox.setValue(false)
    await openOutline(wrapper)
    await wrapper.find('.outline-approve-btn').trigger('click')
    await flushPromises()

    expect(generateFromOutline).toHaveBeenCalledWith('outline-1', 'standard', 2, {
      output_format: 'markdown', auto_images: false, enable_animation: false, api_key_token: 'test-token',
    })
    expect(wrapper.find('.generation-live').exists()).toBe(true)
    expect(wrapper.text()).toContain('正在生成 PPT')
    expect(wrapper.text()).toContain('机会判断')
  })

  it('uses the left quality selection when generating from the outline panel', async () => {
    updateOutline.mockImplementation(async (id, payload) => ({ id, version: 2, slides: payload.slides }))
    approveOutline.mockImplementation(async id => ({ id, version: 2, slides: validSlides }))
    generateFromOutline.mockResolvedValue({ task_id: 'task-refined' })
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await openOutline(wrapper)

    expect(wrapper.find('.config-footer .quality-mode-panel').exists()).toBe(true)
    expect(wrapper.find('.outline-approve-btn').exists()).toBe(true)
    expect(wrapper.find('.quality-mode-panel .generate-btn').exists()).toBe(false)
    expect(wrapper.text()).toContain('第 2 步：审阅大纲并开始生成')
    await wrapper.findAll('.quality-mode-option input')[1].setValue()
    await wrapper.find('.outline-approve-btn').trigger('click')
    await flushPromises()

    expect(generateFromOutline).toHaveBeenCalledWith('outline-1', 'refined', 2, expect.objectContaining({
      api_key_token: 'test-token',
    }))
    expect(wrapper.find('.generation-live').exists()).toBe(true)
  })

  it('renders every outline content block for review', async () => {
    const slides = validSlides.map(slide => ({
      ...slide,
      content_blocks: [
        { type: 'text', content: `${slide.title}论点一`, metadata: {} },
        { type: 'text', content: `${slide.title}论点二`, metadata: {} },
        { type: 'text', content: `${slide.title}论点三`, metadata: {} },
        { type: 'text', content: `${slide.title}论点四`, metadata: {} },
      ],
    }))
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await openOutline(wrapper, slides)
    const firstEditor = wrapper.findAll('.outline-slide-editor')[0]
    expect(firstEditor.findAll('.outline-content-input')).toHaveLength(4)
    expect(firstEditor.findAll('.outline-content-input')[1].element.value).toBe('机会判断论点二')
    await firstEditor.find('.outline-add-block').trigger('click')
    expect(firstEditor.findAll('.outline-content-input')).toHaveLength(5)
  })

  it('shows outline drafting stages in the main panel while waiting', async () => {
    let resolveDraft
    createOutline.mockImplementation(() => new Promise(resolve => { resolveDraft = resolve }))
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await wrapper.find('.form-group textarea').setValue('测试主题')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()

    expect(wrapper.find('.preview-panel .outline-drafting').exists()).toBe(true)
    expect(wrapper.text()).toContain('正在生成大纲')
    expect(wrapper.text()).toContain('分析主题与受众')

    resolveDraft({ id: 'outline-1', version: 1, slides: validSlides })
    await flushPromises()
    expect(wrapper.find('.preview-panel .outline-review-panel').exists()).toBe(true)
    expect(wrapper.find('.outline-drafting').exists()).toBe(false)
  })

  it('shows streamed slides in the main panel while drafting', async () => {
    let onEvent
    createOutline.mockImplementation((_payload, options) => {
      onEvent = options.onEvent
      return new Promise(() => {})
    })
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await wrapper.find('.form-group textarea').setValue('测试主题')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()

    onEvent({ type: 'stage', index: 2, label: '起草页面结构' })
    onEvent({ type: 'slide', slide: validSlides[0] })
    await flushPromises()

    expect(wrapper.find('.outline-drafting').exists()).toBe(true)
    expect(wrapper.text()).toContain('起草页面结构')
    expect(wrapper.find('.outline-drafting .generation-slide-list').text()).toContain('机会判断')
  })

  it('resumes outline drafting after a refresh from sessionStorage', async () => {
    createOutline.mockImplementation(() => new Promise(() => {}))
    sessionStorage.setItem('ppt-generate-session-v1', JSON.stringify({
      workflowStep: 1,
      topic: '刷新时仍在起草',
      slideCount: 'auto',
      selectedTemplate: 'modern',
      outlineDrafting: true,
      outlineStageIndex: 1,
      outlineDraft: null,
      outlineSlides: [validSlides[0]],
      generating: false,
      generatedFileUrl: '',
      generatedSlides: [],
      currentTaskId: '',
    }))
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await flushPromises()

    expect(wrapper.find('.preview-panel .outline-drafting').exists()).toBe(true)
    expect(wrapper.text()).toContain('正在生成大纲')
    expect(wrapper.text()).toContain('机会判断')
    expect(createOutline).toHaveBeenCalledWith(
      expect.objectContaining({ topic: '刷新时仍在起草' }),
      expect.objectContaining({ onEvent: expect.any(Function) }),
    )
  })

  it('restores outline review after a refresh from sessionStorage', async () => {
    sessionStorage.setItem('ppt-generate-session-v1', JSON.stringify({
      workflowStep: 2,
      topic: '刷新后仍在的主题',
      slideCount: 'auto',
      selectedTemplate: 'modern',
      outlineDraft: { id: 'outline-restored', version: 1, slides: validSlides },
      outlineSlides: validSlides,
      generating: false,
      generatedFileUrl: '',
      generatedSlides: [],
      currentTaskId: '',
    }))
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await flushPromises()

    expect(wrapper.find('.form-group textarea').element.value).toBe('刷新后仍在的主题')
    expect(wrapper.find('.preview-panel .outline-review-panel').exists()).toBe(true)
    expect(wrapper.find('.outline-title-input').element.value).toBe('机会判断')
    expect(createOutline).not.toHaveBeenCalled()
  })

  it('reconnects the generating task after a refresh', async () => {
    const socket = { close: vi.fn() }
    const WebSocketMock = vi.fn(function () { return socket })
    vi.stubGlobal('WebSocket', WebSocketMock)
    sessionStorage.setItem('ppt-generate-session-v1', JSON.stringify({
      workflowStep: 3,
      topic: '进行中的主题',
      generating: true,
      currentTaskId: 'task-resume',
      outlineSlides: validSlides,
      generatedFileUrl: '',
      generatedSlides: [],
      progressState: { progress: 0.4, step: 'rendering', message: '正在生成第 1 页...' },
    }))
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await flushPromises()

    expect(WebSocketMock).toHaveBeenCalledWith(expect.stringContaining('/api/v1/ws/ppt/task-resume?'))
    expect(wrapper.find('.generation-live').exists()).toBe(true)
    expect(wrapper.text()).toContain('正在生成第 1 页')
    wrapper.unmount()
    vi.unstubAllGlobals()
  })

  it('hides the quality panel once generation completes', async () => {
    sessionStorage.setItem('ppt-generate-session-v1', JSON.stringify({
      workflowStep: 3,
      topic: '已完成的主题',
      generating: false,
      currentTaskId: 'task-done',
      outlineSlides: validSlides,
      generatedFileUrl: '/api/v1/pptx/download/task-done',
      generatedSlides: [],
      progressState: { progress: 1, step: 'complete', message: 'PPT 生成完成' },
    }))
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await flushPromises()

    expect(wrapper.find('.success-container').exists()).toBe(true)
    expect(wrapper.find('.config-footer .quality-mode-panel').exists()).toBe(false)
    wrapper.unmount()
  })

  it('explains fast renders that reuse an approved outline', async () => {
    sessionStorage.setItem('ppt-generate-session-v1', JSON.stringify({
      workflowStep: 3,
      topic: '已批准的周报',
      generating: false,
      currentTaskId: 'task-fast',
      outlineSlides: validSlides,
      generatedFileUrl: '/api/v1/pptx/download/task-fast',
      generatedSlides: [],
      generationSource: 'approved_outline',
      progressState: { progress: 1, step: 'complete', message: '已按批准大纲渲染完成' },
    }))
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await flushPromises()

    expect(wrapper.find('.generation-source-note').text()).toContain('按已批准的大纲渲染页面')
    wrapper.unmount()
  })

  it('parses an explicit page count from the topic and sends it as num_slides', async () => {
    createOutline.mockResolvedValue({ id: 'outline-4', version: 1, slide_limit: 4, slides: [validSlides[0], validSlides[1], validSlides[0]] })
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await wrapper.find('.form-group textarea').setValue('一份 4 页的 Python 入门培训 PPT')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()

    expect(createOutline.mock.calls[0][0].num_slides).toBe(4)
    expect(wrapper.find('.outline-count-notice').exists()).toBe(false)
    wrapper.unmount()
  })

  it('warns when the topic exceeds 2000 characters and keeps generation disabled', async () => {
    const wrapper = mount(PPTGenerate)
    await flushPromises()

    await wrapper.find('.form-group textarea').setValue('字'.repeat(3150))

    const counter = wrapper.get('.char-count')
    expect(counter.classes()).toContain('is-over-limit')
    expect(counter.text()).toContain('3150 / 2000')
    expect(counter.text()).toContain('超出 1150 字')
    expect(wrapper.get('.char-warning').text()).toContain('主题最多 2000 字')
    expect(wrapper.get('.char-warning').text()).toContain('精简 1150 字')
    expect(wrapper.get('.form-group textarea').attributes('aria-invalid')).toBe('true')
    expect(wrapper.get('.generate-btn').attributes('disabled')).toBeDefined()
    wrapper.unmount()
  })

  it('tells the user when the generated length differs from the requested pages', async () => {
    createOutline.mockResolvedValue({ id: 'outline-short', version: 1, slide_limit: 4, slides: validSlides })
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await wrapper.find('.form-group textarea').setValue('一份 4 页的 Python 入门培训 PPT')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()

    const notice = wrapper.find('.outline-count-notice')
    expect(notice.exists()).toBe(true)
    expect(notice.text()).toContain('已按主题优化为总页数 3（含封面）')

    expect(notice.text()).toContain('与要求的 4 页不同')
    wrapper.unmount()
  })

  it('shows an indeterminate progress bar and a live elapsed timer instead of a frozen 8%', async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date('2026-01-01T00:00:00Z'))
    updateOutline.mockImplementation(async (id, payload) => ({ id, version: 2, slides: payload.slides }))
    approveOutline.mockImplementation(async id => ({ id, version: 2, slides: validSlides }))
    generateFromOutline.mockResolvedValue({ task_id: 'task-progress-1' })
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await wrapper.find('.form-group textarea').setValue('进度测试')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()
    await wrapper.find('.outline-approve-btn').trigger('click')
    await flushPromises()

    expect(wrapper.find('.progress-bar').classes()).toContain('indeterminate')
    expect(wrapper.find('.progress-percentage').text()).toBe('生成中')
    vi.advanceTimersByTime(65000)
    await wrapper.vm.$nextTick()
    expect(wrapper.find('.progress-elapsed').text()).toBe('已用时 1:05')
    vi.useRealTimers()
    wrapper.unmount()
  })

  it('falls back to REST polling when the websocket cannot deliver progress', async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date('2026-01-01T00:00:00Z'))
    const socket = { close: vi.fn() }
    vi.stubGlobal('WebSocket', vi.fn(function () { return socket }))
    updateOutline.mockImplementation(async (id, payload) => ({ id, version: 2, slides: payload.slides }))
    approveOutline.mockImplementation(async id => ({ id, version: 2, slides: validSlides }))
    generateFromOutline.mockResolvedValue({ task_id: 'task-poll-1' })
    api.getTask.mockResolvedValue({
      task_id: 'task-poll-1',
      status: 'success',
      progress: 100,
      progress_message: 'PPT 生成完成',
      result: { ppt_id: 'task-poll-1', filename: 'task-poll-1.pptx' },
    })
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await wrapper.find('.form-group textarea').setValue('轮询兜底')
    await wrapper.find('.generate-btn').trigger('click')
    await flushPromises()
    await wrapper.find('.outline-approve-btn').trigger('click')
    await flushPromises()

    vi.advanceTimersByTime(3200)
    await flushPromises()

    expect(api.getTask).toHaveBeenCalledWith('task-poll-1')
    expect(wrapper.find('.success-container').exists()).toBe(true)
    expect(wrapper.find('.generation-live').exists()).toBe(false)
    vi.useRealTimers()
    wrapper.unmount()
  })

  it('shows history titles from the backend and opens preview', async () => {
    api.ppt.getHistory.mockResolvedValueOnce({
      records: [{
        task_id: 'hist-1',
        title: '季度经营汇报',
        slide_count: 12,
        has_file: true,
        created_at: '2026-09-12T08:00:00',
      }],
    })
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('季度经营汇报')
    expect(wrapper.text()).toContain('可预览')
    expect(wrapper.text()).not.toContain('未命名')
    await wrapper.find('.history-preview-btn').trigger('click')
    expect(push).toHaveBeenCalledWith('/ppt-preview/hist-1')
  })

  it('confirms history deletion in a product dialog and offers undo', async () => {
    api.ppt.getHistory.mockResolvedValue({
      records: [{
        task_id: 'hist-delete',
        title: '待删除周报',
        slide_count: 6,
        has_file: true,
        created_at: '2026-09-12T08:00:00',
      }],
    })
    api.ppt.deleteHistory.mockResolvedValueOnce({ success: true, trash_id: 'a'.repeat(32) })
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()

    await wrapper.find('.history-action-btn.delete').trigger('click')
    await flushPromises()

    expect(ElMessageBox.confirm).toHaveBeenCalledWith(
      expect.stringContaining('撤销'),
      '删除 PPT',
      expect.objectContaining({ type: 'warning' }),
    )
    expect(api.ppt.deleteHistory).toHaveBeenCalledWith('hist-delete')
    expect(wrapper.findAll('.history-card')).toHaveLength(0)
    expect(wrapper.find('.history-undo-bar').text()).toContain('待删除周报')

    await wrapper.find('.history-undo-bar button').trigger('click')
    await flushPromises()
    expect(api.ppt.restoreHistory).toHaveBeenCalledWith('a'.repeat(32))
    expect(ElMessage.success).toHaveBeenCalledWith('已撤销删除')
    wrapper.unmount()
  })

  it('shows the slide count returned by the slides endpoint', async () => {
    api.ppt.getHistory.mockResolvedValueOnce({
      records: [{
        task_id: 'hist-count',
        title: '页数对齐',
        slide_count: 4,
        has_file: true,
        created_at: '2026-09-12T08:00:00',
      }],
    })
    api.ppt.getPPTSlides.mockResolvedValueOnce({ slide_count: 3, slides: [{}, {}, {}] })
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()

    expect(api.ppt.getPPTSlides).toHaveBeenCalledWith('hist-count')
    expect(wrapper.find('.history-card-meta').text()).toContain('3 页')
    expect(wrapper.find('.history-card-meta').text()).not.toContain('4 页')
    wrapper.unmount()
  })

  it('loads the remaining PPT history pages instead of stopping at 20 records', async () => {
    const makeRecord = index => ({
      task_id: `hist-page-${index}`,
      title: `历史 ${index}`,
      slide_count: 6,
      has_file: true,
      created_at: '2026-09-12T08:00:00'
    })
    const firstPage = Array.from({ length: 20 }, (_, index) => makeRecord(index + 1))
    const secondPage = Array.from({ length: 5 }, (_, index) => makeRecord(index + 21))
    api.ppt.getHistory
      .mockResolvedValueOnce({
        records: firstPage,
        total: 25,
        page: 1,
        page_size: 20,
        total_pages: 2
      })
      .mockResolvedValueOnce({
        records: secondPage,
        total: 25,
        page: 2,
        page_size: 20,
        total_pages: 2
      })
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()

    expect(wrapper.findAll('.history-card')).toHaveLength(20)
    expect(wrapper.get('.history-count').text()).toContain('20 / 25 条')
    expect(wrapper.get('.history-load-more').text()).toContain('还有 5 条')

    await wrapper.get('.history-load-more-btn').trigger('click')
    await flushPromises()

    expect(api.ppt.getHistory).toHaveBeenLastCalledWith(2, 20)
    expect(wrapper.findAll('.history-card')).toHaveLength(25)
    expect(wrapper.get('.history-list-end').text()).toBe('已显示全部 25 条')
    wrapper.unmount()
  })

  it('refreshes history from the panel header and exposes accessible labels', async () => {
    api.ppt.getHistory
      .mockResolvedValueOnce({
        records: [{
          task_id: 'hist-old',
          title: '刷新前',
          slide_count: 3,
          has_file: true,
          created_at: '2026-09-12T08:00:00'
        }],
        total: 1,
        page: 1
      })
      .mockResolvedValueOnce({
        records: [{
          task_id: 'hist-new',
          title: '刷新后',
          slide_count: 4,
          has_file: true,
          created_at: '2026-09-12T09:00:00'
        }],
        total: 1,
        page: 1
      })
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()

    expect(wrapper.get('.history-card-title').text()).toBe('刷新前')
    const refresh = wrapper.get('.history-refresh-btn')
    expect(refresh.attributes('aria-label')).toBe('刷新 PPT 生成历史')
    expect(wrapper.get('.close-btn').attributes('aria-label')).toBe('关闭生成历史')

    await refresh.trigger('click')
    await flushPromises()

    expect(api.ppt.getHistory).toHaveBeenLastCalledWith(1, 20)
    expect(wrapper.get('.history-card-title').text()).toBe('刷新后')
    wrapper.unmount()
  })

  it('hides the scenario line when a template has no scenarios', async () => {
    api.ppt.getTemplates.mockResolvedValueOnce({
      templates: [{ id: 'plain', name_zh: '无场景模板', description: '简洁模板', scenarios: [] }],
    })
    const wrapper = mount(PPTGenerate)
    await flushPromises()

    expect(wrapper.text()).toContain('简洁模板')
    expect(wrapper.text()).not.toContain('场景信息暂缺')
    wrapper.unmount()
  })

  it('loads a finished history item into the success panel', async () => {
    api.ppt.getHistory.mockResolvedValueOnce({
      records: [{ task_id: 'hist-2', title: '加载这份', slide_count: 8, has_file: true, created_at: '2026-09-12T08:00:00' }],
    })
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()
    expect(wrapper.find('.history-load-btn').text()).toBe('打开成品')
    await wrapper.find('.history-load-btn').trigger('click')
    await flushPromises()
    expect(wrapper.find('.preview-btn').exists()).toBe(true)
    await wrapper.find('.preview-btn').trigger('click')
    expect(push).toHaveBeenCalledWith('/ppt-preview/hist-2')
  })

  it('restores an editable outline from history metadata', async () => {
    api.ppt.getHistory.mockResolvedValueOnce({
      records: [{
        task_id: 'hist-outline',
        title: '历史大纲',
        slide_count: 3,
        has_file: true,
        outline_id: 'outline-hist',
        outline_version: 2,
        created_at: '2026-09-12T08:00:00',
      }],
    })
    getOutline.mockResolvedValueOnce({ id: 'outline-hist', version: 2, slides: validSlides })
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()

    expect(wrapper.find('.history-load-btn').text()).toBe('载入大纲')
    await wrapper.find('.history-load-btn').trigger('click')
    await flushPromises()

    expect(getOutline).toHaveBeenCalledWith('outline-hist', 2)
    expect(wrapper.find('.preview-panel .outline-review-panel').exists()).toBe(true)
    expect(wrapper.find('.outline-title-input').element.value).toBe('机会判断')
    expect(wrapper.find('.success-container').exists()).toBe(false)
    expect(ElMessage.success).toHaveBeenCalledWith('已载入历史大纲，可修改后重新生成')
    wrapper.unmount()
  })

  it('sends the user straight to the preview editor when modifying a finished deck', async () => {
    api.ppt.getHistory.mockResolvedValueOnce({
      records: [{ task_id: 'hist-3', title: '可修改', slide_count: 5, has_file: true, created_at: '2026-09-12T08:00:00' }],
    })
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await flushPromises()
    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()
    await wrapper.find('.history-load-btn').trigger('click')
    await flushPromises()
    await wrapper.find('.modify-btn').trigger('click')
    await flushPromises()
    expect(push).toHaveBeenCalledWith({ path: '/ppt-preview/hist-3', query: { panel: 'edit' } })
    expect(wrapper.find('.modify-panel').exists()).toBe(false)
    wrapper.unmount()
  })

  it('clears the previous result when loading a history item without a file', async () => {
    api.ppt.getHistory.mockResolvedValue({
      records: [
        { task_id: 'hist-ok', title: '有成品', slide_count: 5, has_file: true, created_at: '2026-09-12T08:00:00' },
        { task_id: 'hist-empty', title: '只有主题', slide_count: 3, has_file: false, created_at: '2026-09-11T08:00:00' },
      ],
    })
    const wrapper = mount(PPTGenerate, { attachTo: document.body })
    await flushPromises()
    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()

    const loadButtons = wrapper.findAll('.history-load-btn')
    await loadButtons[0].trigger('click')
    await flushPromises()
    expect(wrapper.find('.success-container').exists()).toBe(true)

    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()
    expect(wrapper.findAll('.history-load-btn')[1].text()).toBe('载入主题')
    await wrapper.findAll('.history-load-btn')[1].trigger('click')
    await flushPromises()

    expect(wrapper.find('.success-container').exists()).toBe(false)
    expect(wrapper.find('.preview-panel').text()).not.toContain('生成成功')
    expect(wrapper.find('textarea').element.value).toBe('只有主题')
    expect(ElMessage.info).toHaveBeenCalledWith(expect.stringContaining('没有成品文件'))
    wrapper.unmount()
  })

  it('shows a history load error with retry', async () => {
    api.ppt.getHistory.mockRejectedValueOnce(new Error('网络失败'))
    const wrapper = mount(PPTGenerate)
    await flushPromises()
    await wrapper.find('.header-btn').trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('网络失败')
    api.ppt.getHistory.mockResolvedValueOnce({ records: [] })
    await wrapper.find('.history-empty button').trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('暂无历史记录')
  })
})
