import { flushPromises, mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const { push, regenerateOutlineSlide, route } = vi.hoisted(() => ({
  push: vi.fn(),
  regenerateOutlineSlide: vi.fn(),
  route: { params: { id: 'task-1' }, query: {} },
}))

vi.mock('vue-router', () => ({
  useRoute: () => route,
  useRouter: () => ({ push, go: vi.fn() }),
}))

vi.mock('@/stores/apikey', () => ({
  useApiKeyStore: () => ({ siliconflowKey: { token: 'user-token' } }),
}))

vi.mock('@/utils/api/index', () => ({
  api: {
    ppt: {
      previewPPTHtml: vi.fn().mockRejectedValue(new Error('no html preview')),
      getPPTSlides: vi.fn().mockResolvedValue({ slides: [] }),
      getQualityReport: vi.fn().mockResolvedValue({
        overall_score: 88,
        quality_mode: 'refined',
        outline_version: 2,
        outline_id: 'outline-1',
        slide_scores: { 'slide-1': 96, 'slide-2': 80 },
        issues: [{
          slide_id: 'slide-2',
          issue_type: 'text_overflow',
          severity: 'high',
          message: '文本超出文本框边界',
          fix_action: 'reduce_text_or_switch_layout',
        }],
        reflow_attempts: { 'slide-2': 2 },
      }),
      regenerateOutlineSlide,
      generateFromOutline: vi.fn(),
      getOutline: vi.fn(),
      modifyPpt: vi.fn(),
    },
  },
}))

vi.mock('element-plus', () => ({
  ElMessage: { success: vi.fn(), error: vi.fn(), info: vi.fn() },
}))

import PPTPreview from './PPTPreview.vue'
import { api } from '@/utils/api/index'
import { ElMessage } from 'element-plus'

describe('PPTPreview quality report', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    route.query = {}
    api.ppt.downloadPDF = vi.fn().mockRejectedValue(new Error('PDF unavailable'))
    api.ppt.getPPTSlides.mockResolvedValue({ slides: [{ title: '测试页', content_blocks: [{ content: '结构内容' }] }] })
    api.ppt.getOutline.mockResolvedValue({ id: 'outline-1', version: 2, slides: [{
      id: 'slide-2', position: 0, title: '原标题', key_message: '原结论', speaker_notes: '备注',
      content_blocks: [{ type: 'text', content: '原正文', metadata: { source: '保留' } }],
    }] })
  })

  it('submits actual edits with the preview version and tracks export in place', async () => {
    regenerateOutlineSlide.mockResolvedValue({ task_id: 'task-2' })
    api.getTask = vi.fn().mockResolvedValue({ status: 'completed', result: { ppt_id: 'task-2' } })
    const wrapper = mount(PPTPreview)
    await vi.waitFor(() => expect(wrapper.text()).toContain('生成质量 88'))

    expect(wrapper.text()).toContain('第 1 页 96 分')
    expect(wrapper.text()).toContain('第 2 页 80 分')
    expect(wrapper.text()).toContain('文本溢出')
    expect(wrapper.text()).toContain('第 2 页：文本超出文本框边界')
    expect(wrapper.text()).not.toContain('slide-1 96')
    expect(wrapper.text()).toContain('缩减文本或切换布局')
    expect(wrapper.text()).toContain('需人工复核')
    await vi.waitFor(() => expect(wrapper.text()).toContain('结构内容'))
    expect(wrapper.text()).toContain('结构预览')
    expect(wrapper.text()).toContain('重新导出整份 PPTX')
    expect(wrapper.find('.slide-edit-actions').exists()).toBe(true)
    expect(api.ppt.getOutline).toHaveBeenCalledWith('outline-1', 2)
    await wrapper.find('.slide-title-input').setValue('更新标题')
    await wrapper.find('.slide-block-input').setValue('更新正文')
    await wrapper.find('form').trigger('submit')
    await flushPromises()
    expect(regenerateOutlineSlide).toHaveBeenCalledWith('outline-1', 'slide-2', 'refined', expect.objectContaining({
      title: '更新标题', key_message: '原结论', speaker_notes: '备注',
      content_blocks: [{ type: 'text', content: '更新正文', metadata: { source: '保留' } }],
    }), 2, { auto_images: true, enable_animation: true, api_key_token: 'user-token', instruction: '' })
    expect(push).not.toHaveBeenCalled()
    await vi.waitFor(() => expect(wrapper.text()).toContain('新版本已导出'))
    await wrapper.find('.slide-open-version').trigger('click')
    expect(push).toHaveBeenCalledWith('/ppt-preview/task-2')
    wrapper.unmount()
  })

  it('sends the slide instruction so the backend maps it to the right field', async () => {
    regenerateOutlineSlide.mockResolvedValue({ task_id: 'task-3' })
    api.getTask = vi.fn().mockResolvedValue({ status: 'running', progress: 20 })
    const wrapper = mount(PPTPreview)
    await flushPromises()
    await wrapper.find('.slide-instruction-input').setValue('把本页标题改成「本周产出与关键指标」')
    await wrapper.find('form').trigger('submit')
    await flushPromises()
    expect(regenerateOutlineSlide).toHaveBeenCalledWith('outline-1', 'slide-2', 'refined', expect.any(Object), 2, expect.objectContaining({
      instruction: '把本页标题改成「本周产出与关键指标」',
    }))
    expect(wrapper.text()).toContain('正在导出新版本')
    wrapper.unmount()
  })

  it('allows an instruction-only submit without blocking on blank fields', async () => {
    regenerateOutlineSlide.mockResolvedValue({ task_id: 'task-4' })
    api.getTask = vi.fn().mockResolvedValue({ status: 'running', progress: 10 })
    const wrapper = mount(PPTPreview)
    await flushPromises()
    await wrapper.find('.slide-title-input').setValue('')
    await wrapper.find('.slide-message-input').setValue('')
    await wrapper.find('.slide-block-input').setValue('')
    await wrapper.find('.slide-instruction-input').setValue('把本页标题改成「新的周报标题」')
    await wrapper.find('form').trigger('submit')
    await flushPromises()
    expect(wrapper.text()).not.toContain('请填写页面标题、核心结论和正文')
    expect(regenerateOutlineSlide).toHaveBeenCalledWith('outline-1', 'slide-2', 'refined', expect.objectContaining({
      title: '', key_message: '',
    }), 2, expect.objectContaining({ instruction: '把本页标题改成「新的周报标题」' }))
    wrapper.unmount()
  })

  it('maps deduped outline ids to the deck page number instead of the id suffix', async () => {
    api.ppt.getQualityReport.mockResolvedValueOnce({
      overall_score: 90,
      quality_mode: 'standard',
      outline_version: 9,
      outline_id: 'outline-1',
      slide_scores: { 'slide-2': 90, 'slide-3': 90, 'slide-3-2': 90 },
      issues: [{ slide_id: 'slide-3-2', issue_type: 'placeholder_content', severity: 'high', message: '正文包含未替换的占位内容' }],
      reflow_attempts: {},
    })
    api.ppt.getOutline.mockResolvedValueOnce({
      id: 'outline-1',
      version: 9,
      slides: [
        { id: 'slide-2', position: 0, title: '本周进展', key_message: '结论', content_blocks: [{ content: '正文' }] },
        { id: 'slide-3', position: 1, title: '风险与应对', key_message: '结论', content_blocks: [{ content: '正文' }] },
        { id: 'slide-3-2', position: 2, title: '关键选择', key_message: '结论', content_blocks: [{ content: '正文' }] },
      ],
    })
    const wrapper = mount(PPTPreview)
    await vi.waitFor(() => expect(wrapper.text()).toContain('生成质量 90'))
    expect(wrapper.text()).toContain('第 2 页 90 分')
    expect(wrapper.text()).toContain('第 3 页 90 分')
    expect(wrapper.text()).toContain('第 4 页 90 分')
    expect(wrapper.text()).toContain('第 4 页：正文包含未替换的占位内容')
    expect(wrapper.text()).not.toContain('第 2 页：正文包含未替换的占位内容')
    wrapper.unmount()
  })

  it('numbers structure cards from the page_number returned by the API', async () => {
    api.ppt.getPPTSlides.mockResolvedValueOnce({
      slides: [
        { type: 'cover', title: '封面页', page_number: 1 },
        { type: 'content', title: '内容页', content_blocks: [{ content: '正文' }], page_number: 2 },
      ],
    })
    const wrapper = mount(PPTPreview)

    await vi.waitFor(() => expect(wrapper.text()).toContain('内容页'))
    expect(wrapper.text()).toContain('第 1 页')
    expect(wrapper.text()).toContain('封面')
    expect(wrapper.text()).toContain('第 2 页')
    wrapper.unmount()
  })

  it.each([null, 'vision_review_unavailable: fake-secret'])('shows safe actionable degradation with stage %s', async stage => {
    api.ppt.getQualityReport.mockResolvedValueOnce({ overall_score: 88, quality_mode: 'refined', degraded_stage: stage,
      issues: [{ issue_type: 'vision_review_unavailable', message: 'Authorization: Bearer fake-secret' }],
    })
    const wrapper = mount(PPTPreview)
    await flushPromises()
    const warning = wrapper.find('.quality-report-warning')
    expect(warning.text()).toContain('视觉复审未完成')
    expect(warning.text()).toContain('PDF 渲染依赖')
    expect(wrapper.text()).not.toContain('fake-secret')
    await warning.find('button').trigger('click')
    expect(push).toHaveBeenCalledWith('/settings')
    api.ppt.downloadPPT = vi.fn().mockRejectedValueOnce(new Error('Authorization: Bearer fake-secret'))
    await warning.findAll('button')[1].trigger('click')
    await flushPromises()
    expect(api.ppt.downloadPPT).toHaveBeenCalledWith('task-1', 'pptx')
    expect(ElMessage.error).toHaveBeenCalledWith('成品下载失败，请稍后重试或检查登录状态。')
    wrapper.unmount()
  })

  it('retains edits after dispatch failure and retries the saved version', async () => {
    regenerateOutlineSlide.mockRejectedValueOnce(Object.assign(new Error('修改已保存，导出失败'), { savedVersion: 3 }))
    api.ppt.generateFromOutline.mockResolvedValue({ task_id: 'retry-task' })
    const wrapper = mount(PPTPreview)
    await flushPromises()
    await wrapper.find('.slide-title-input').setValue('保留修改')
    await wrapper.find('form').trigger('submit')
    await flushPromises()
    expect(wrapper.find('.slide-title-input').element.value).toBe('保留修改')
    expect(wrapper.text()).toContain('重试导出已保存版本')
    expect(push).not.toHaveBeenCalled()
    await wrapper.find('form').trigger('submit')
    await flushPromises()
    expect(regenerateOutlineSlide).toHaveBeenCalledTimes(1)
    expect(api.ppt.generateFromOutline).toHaveBeenCalledWith('outline-1', 'refined', 3, expect.any(Object))
    expect(push).not.toHaveBeenCalled()
    expect(wrapper.text()).toContain('正在导出新版本')
    wrapper.unmount()
  })

  it('prefers the authenticated PDF artifact and releases its URL on unmount', async () => {
    const blob = new Blob(['%PDF'], { type: 'application/pdf' })
    api.ppt.downloadPDF.mockResolvedValue(blob)
    URL.createObjectURL = vi.fn().mockReturnValue('blob:rendered-pdf')
    URL.revokeObjectURL = vi.fn()
    const wrapper = mount(PPTPreview)
    await vi.waitFor(() => expect(wrapper.find('iframe').attributes('src')).toBe('blob:rendered-pdf'))
    expect(wrapper.text()).toContain('成品 PDF 预览')
    expect(wrapper.text()).toContain('生成质量 88')
    expect(wrapper.text()).not.toContain('暂无幻灯片数据')
    expect(api.ppt.previewPPTHtml).not.toHaveBeenCalled()
    wrapper.unmount()
    expect(URL.revokeObjectURL).toHaveBeenCalledWith('blob:rendered-pdf')
  })

  it('shows HTML fallback without a contradictory empty state', async () => {
    api.ppt.previewPPTHtml.mockResolvedValueOnce('<html><body>结构内容</body></html>')
    const wrapper = mount(PPTPreview)
    await vi.waitFor(() => expect(wrapper.find('iframe').exists()).toBe(true))
    expect(wrapper.text()).toContain('结构预览')
    expect(wrapper.text()).not.toContain('暂无幻灯片数据')
    wrapper.unmount()
  })

  it('keeps the deck stage beside the quality inspector', async () => {
    const wrapper = mount(PPTPreview)
    await flushPromises()
    expect(wrapper.find('.preview-workspace').exists()).toBe(true)
    expect(wrapper.find('.preview-stage').exists()).toBe(true)
    expect(wrapper.find('.preview-inspector').exists()).toBe(true)
    expect(wrapper.find('.preview-inspector .quality-report-card').exists()).toBe(true)
    wrapper.unmount()
  })

  it('focuses the slide editor when opened with panel=edit', async () => {
    route.query = { panel: 'edit' }
    const scrollSpy = vi.fn()
    Element.prototype.scrollIntoView = scrollSpy
    const wrapper = mount(PPTPreview, { attachTo: document.body })
    await vi.waitFor(() => expect(wrapper.find('.slide-instruction-input').exists()).toBe(true))
    await flushPromises()

    expect(scrollSpy).toHaveBeenCalled()
    expect(document.activeElement).toBe(wrapper.find('.slide-instruction-input').element)
    wrapper.unmount()
  })

  it('falls back to direct modification for a deck without an editable outline', async () => {
    route.query = { panel: 'edit' }
    api.ppt.getQualityReport.mockResolvedValueOnce(null)
    api.ppt.getPPTSlides.mockResolvedValueOnce({
      slides: [
        { type: 'cover', title: '封面页', page_number: 1 },
        { type: 'key_points', title: '内容页', content_blocks: [{ content: '正文' }], page_number: 2 },
      ],
    })
    api.ppt.modifyPpt.mockResolvedValueOnce({ success: true, message: '修改完成', task_id: 'task-new' })
    const wrapper = mount(PPTPreview, { attachTo: document.body })
    await flushPromises()

    expect(wrapper.find('.slide-instruction-input').exists()).toBe(true)
    expect(wrapper.text()).toContain('第 1 页')
    expect(wrapper.text()).toContain('封面页')
    expect(wrapper.text()).toContain('第 2 页')
    expect(wrapper.text()).toContain('内容页')
    await wrapper.find('.slide-instruction-input').setValue('把标题改成「新的封面标题」')
    await wrapper.find('form').trigger('submit')
    await flushPromises()
    expect(api.ppt.modifyPpt).toHaveBeenCalledWith(
      'task-1',
      '第1页：把标题改成「新的封面标题」',
      'user-token',
      false,
    )
    expect(wrapper.text()).toContain('新版本已导出')
    wrapper.unmount()
  })

  it('does not request an outline when the history record has no outline id', async () => {
    route.query = { panel: 'edit' }
    api.ppt.getQualityReport.mockResolvedValueOnce({
      overall_score: 82,
      quality_mode: 'standard',
      outline_id: null,
      outline_version: null,
      slide_scores: { 'slide-1': 82, 'slide-2': 82 },
      issues: [],
      reflow_attempts: {},
    })
    api.ppt.getPPTSlides.mockResolvedValueOnce({
      slides: [
        { type: 'cover', title: '封面页', page_number: 1 },
        { type: 'key_points', title: '内容页', content_blocks: [{ content: '正文' }], page_number: 2 },
      ],
    })
    api.ppt.modifyPpt.mockResolvedValueOnce({ success: true, message: '修改完成', task_id: 'task-new' })
    const wrapper = mount(PPTPreview, { attachTo: document.body })
    await flushPromises()

    expect(api.ppt.getOutline).not.toHaveBeenCalled()
    expect(wrapper.find('.slide-page-picker').exists()).toBe(true)
    expect(wrapper.find('.slide-edit-panel select').exists()).toBe(false)
    expect(wrapper.text()).toContain('第 1 页')
    expect(wrapper.text()).toContain('封面页')
    expect(wrapper.text()).toContain('第 2 页')
    expect(wrapper.text()).toContain('内容页')

    await wrapper.findAll('.slide-page-option')[0].trigger('click')
    await wrapper.find('.slide-instruction-input').setValue('把封面标题改成「新的封面标题」')
    await wrapper.find('form').trigger('submit')
    await flushPromises()

    expect(api.ppt.modifyPpt).toHaveBeenCalledWith(
      'task-1',
      '第1页：把封面标题改成「新的封面标题」',
      'user-token',
      false,
    )
    wrapper.unmount()
  })

  it('falls back to direct editing when the referenced outline version is missing', async () => {
    api.ppt.getOutline.mockRejectedValueOnce(new Error('大纲不存在'))
    const wrapper = mount(PPTPreview)
    await vi.waitFor(() => expect(wrapper.find('.slide-instruction-input').exists()).toBe(true))

    expect(wrapper.text()).toContain('已切换为直接修改当前成品')
    expect(wrapper.text()).not.toContain('大纲不存在')
    expect(wrapper.find('.slide-edit-panel [role="alert"]').exists()).toBe(false)
    wrapper.unmount()
  })

  it('distinguishes load failure from an empty deck and retries (FRESCAN-29)', async () => {
    api.ppt.getPPTSlides.mockRejectedValueOnce(new Error('幻灯片服务不可用'))
    const wrapper = mount(PPTPreview)
    await vi.waitFor(() => expect(wrapper.text()).toContain('幻灯片加载失败'))
    const failure = wrapper.find('[role="alert"]')
    expect(failure.text()).toContain('幻灯片服务不可用')
    expect(wrapper.text()).not.toContain('暂无幻灯片数据')

    api.ppt.getPPTSlides.mockResolvedValueOnce({ slides: [{ title: '恢复页', content_blocks: [{ content: '恢复内容' }] }] })
    await failure.find('button').trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('恢复内容')
    expect(wrapper.text()).not.toContain('幻灯片加载失败')
    wrapper.unmount()
  })
})
