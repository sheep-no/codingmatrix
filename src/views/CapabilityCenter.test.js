import { flushPromises, mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const apiMock = vi.hoisted(() => ({
  listSkills: vi.fn(),
  listWorkspaceSkills: vi.fn(),
  uploadSkill: vi.fn(),
  deleteSkill: vi.fn(),
  listAgentHostSessions: vi.fn(),
  listKnowledgeDocs: vi.fn(),
  uploadKnowledge: vi.fn(),
  deleteKnowledgeDoc: vi.fn(),
  retryKnowledgeDoc: vi.fn(),
  aicloud: { searchKnowledge: vi.fn() },
  analyzeImage: vi.fn(),
  executeCode: vi.fn()
}))

const userState = vi.hoisted(() => ({ admin: true }))

vi.mock('@/utils/api/index', () => ({ api: apiMock }))
vi.mock('@/stores/user', () => ({
  useUserStore: () => ({ get isAdmin() { return userState.admin } })
}))
vi.mock('@/stores/apikey', () => ({
  useApiKeyStore: () => ({ siliconflowKey: { token: 'user-token' } })
}))

import CapabilityCenter from './CapabilityCenter.vue'

function mountCapabilityCenter() {
  return mount(CapabilityCenter, {
    global: {
      mocks: { $router: { push: vi.fn() } }
    }
  })
}

async function openTab(wrapper, label) {
  const button = wrapper.findAll('[role="tab"]').find(tab => tab.get('span').text() === label)
  await button.trigger('click')
  await flushPromises()
}

describe('CapabilityCenter', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    userState.admin = true
    apiMock.listSkills.mockResolvedValue([])
    apiMock.listWorkspaceSkills.mockResolvedValue([])
    apiMock.listAgentHostSessions.mockResolvedValue([])
    apiMock.listKnowledgeDocs.mockResolvedValue([])
    apiMock.deleteSkill.mockResolvedValue(undefined)
    apiMock.deleteKnowledgeDoc.mockResolvedValue({ success: true })
    apiMock.retryKnowledgeDoc.mockResolvedValue({ status: 'success', chunk_count: 1 })
  })

  it('shows an upgrade hint for admin-only tabs without calling admin endpoints', async () => {
    userState.admin = false
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '知识库')
    expect(apiMock.listKnowledgeDocs).not.toHaveBeenCalled()
    expect(wrapper.text()).toContain('需要管理员权限')

    await openTab(wrapper, '代码沙箱')
    expect(wrapper.text()).toContain('需要管理员权限')
    expect(apiMock.executeCode).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('loads the knowledge tab for administrators', async () => {
    apiMock.listKnowledgeDocs.mockResolvedValue([{ id: 1, filename: '指南.md', chunk_count: 3 }])
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '知识库')
    expect(apiMock.listKnowledgeDocs).toHaveBeenCalledOnce()
    expect(wrapper.text()).toContain('指南.md')
    expect(wrapper.text()).not.toContain('需要管理员权限')
    wrapper.unmount()
  })

  it('loads an inactive tab on first entry and caches its result', async () => {
    const wrapper = mountCapabilityCenter()

    expect(apiMock.listSkills).not.toHaveBeenCalled()
    await openTab(wrapper, 'Skills/技能')
    expect(apiMock.listSkills).toHaveBeenCalledOnce()
    expect(wrapper.text()).toContain('暂无自定义 Skills/技能')

    await openTab(wrapper, '视觉工具')
    await openTab(wrapper, 'Skills/技能')
    expect(apiMock.listSkills).toHaveBeenCalledOnce()
  })

  it('shows a panel error and retries the failed request', async () => {
    apiMock.listSkills
      .mockRejectedValueOnce(new Error('服务暂不可用'))
      .mockResolvedValueOnce([{ name: 'review', category: 'workflow' }])
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, 'Skills/技能')
    expect(wrapper.text()).toContain('服务暂不可用')

    await wrapper.get('.state-action').trigger('click')
    await flushPromises()
    expect(apiMock.listSkills).toHaveBeenCalledTimes(2)
    expect(wrapper.text()).toContain('review · workflow')
  })

  it('requires confirmation before deleting a skill', async () => {
    apiMock.listSkills.mockResolvedValue([{ name: 'review', category: 'workflow' }])
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, 'Skills/技能')
    const deleteButton = wrapper.findAll('button').find(button => button.text() === '删除')
    await deleteButton.trigger('click')
    await flushPromises()
    expect(wrapper.get('.confirm-dialog').text()).toContain('确认删除 Skill「review」')

    const cancel = wrapper.findAll('.confirm-dialog button').find(button => button.text() === '取消')
    await cancel.trigger('click')
    await flushPromises()
    expect(apiMock.deleteSkill).not.toHaveBeenCalled()

    await deleteButton.trigger('click')
    await flushPromises()
    const confirm = wrapper.findAll('.confirm-dialog button').find(button => button.text() === '确定')
    await confirm.trigger('click')
    await flushPromises()
    expect(apiMock.deleteSkill).toHaveBeenCalledWith('review')
    expect(apiMock.listSkills).toHaveBeenCalledTimes(2)
  })

  it('shows built-in workspace skills without delete actions', async () => {
    apiMock.listWorkspaceSkills.mockResolvedValue([
      { name: 'feature-design', description: '需求设计', source: 'workspace' }
    ])
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, 'Skills/技能')

    expect(wrapper.text()).toContain('feature-design · 内置')
    expect(wrapper.findAll('button').some(button => button.text() === '删除')).toBe(false)
    wrapper.unmount()
  })

  it('shows the backend reason when skill upload is rejected', async () => {
    apiMock.uploadSkill.mockRejectedValue(
      new Error("Skill '巡检' 已存在，请使用更新接口")
    )
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, 'Skills/技能')
    const inputs = wrapper.findAll('.form-grid input')
    await inputs[0].setValue('巡检')
    await wrapper.get('.form-grid textarea').setValue('说明内容')
    await wrapper.get('button.primary').trigger('click')
    await flushPromises()

    expect(wrapper.text()).toContain('已存在，请使用更新接口')
    wrapper.unmount()
  })

  it('accepts Chinese skill names that the backend allows', async () => {
    apiMock.listSkills.mockResolvedValue([])
    apiMock.uploadSkill.mockResolvedValue({ name: '巡检测试技能3' })
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, 'Skills/技能')
    const inputs = wrapper.findAll('.form-grid input')
    await inputs[0].setValue('巡检测试技能3')
    await wrapper.get('.form-grid textarea').setValue('巡检用说明内容。')
    const submit = wrapper.get('button.primary')
    expect(submit.attributes('disabled')).toBeUndefined()
    await submit.trigger('click')
    await flushPromises()

    expect(apiMock.uploadSkill).toHaveBeenCalledWith(expect.objectContaining({ name: '巡检测试技能3' }))
    expect(apiMock.listSkills).toHaveBeenCalledTimes(2)
    wrapper.unmount()
  })

  it('explains why an invalid skill name cannot be submitted', async () => {
    apiMock.listSkills.mockResolvedValue([])
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, 'Skills/技能')
    const inputs = wrapper.findAll('.form-grid input')
    await inputs[0].setValue('9bad-name')
    await wrapper.get('.form-grid textarea').setValue('说明内容')

    expect(wrapper.get('button.primary').attributes('disabled')).toBeDefined()
    expect(wrapper.text()).toContain('名称需以字母或汉字开头')
    wrapper.unmount()
  })

  it('confirms and deletes a knowledge document without window.confirm', async () => {
    apiMock.listKnowledgeDocs.mockResolvedValue([{ id: 'doc-1', filename: 'kb3.txt', chunk_count: 1 }])
    const windowConfirm = vi.spyOn(window, 'confirm')
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '知识库')
    await wrapper.get('.list-row button').trigger('click')
    await flushPromises()
    expect(windowConfirm).not.toHaveBeenCalled()

    const confirm = wrapper.findAll('.confirm-dialog button').find(button => button.text() === '确定')
    await confirm.trigger('click')
    await flushPromises()
    expect(apiMock.deleteKnowledgeDoc).toHaveBeenCalledWith('doc-1')
    expect(apiMock.listKnowledgeDocs).toHaveBeenCalledTimes(2)
    windowConfirm.mockRestore()
  })

  it('searches the aicloud knowledge index and explains empty results', async () => {
    apiMock.aicloud.searchKnowledge.mockResolvedValue({ results: [] })
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '知识库')
    const input = wrapper.get('input[aria-label="搜索知识库内容"]')
    expect(input.attributes('aria-describedby')).toBe('knowledge-search-tip')
    expect(input.attributes('placeholder')).toContain('用一句话描述要查的内容')

    await input.setValue('MonkeyCode')
    await wrapper.get('.search-form').trigger('submit')
    await flushPromises()

    expect(apiMock.aicloud.searchKnowledge).toHaveBeenCalledWith('MonkeyCode')
    expect(wrapper.text()).toContain('未找到相关内容')
    expect(wrapper.get('#knowledge-search-tip').text()).toContain('语义相似度')
    expect(wrapper.text()).toContain('建议换一句更完整的描述')
    wrapper.unmount()
  })

  it('supports keyboard tab navigation and associates the selected panel', async () => {
    const wrapper = mountCapabilityCenter()
    await wrapper.get('#tab-vision').trigger('keydown', { key: 'ArrowDown' })
    await flushPromises()
    expect(wrapper.get('#tab-knowledge').attributes('aria-selected')).toBe('true')
    expect(wrapper.get('#tab-knowledge').attributes('tabindex')).toBe('0')
    expect(wrapper.get('#tab-vision').attributes('tabindex')).toBe('-1')
    expect(wrapper.get('[role="tabpanel"]').attributes('aria-labelledby')).toBe('tab-knowledge')
    expect(apiMock.listKnowledgeDocs).toHaveBeenCalledOnce()
    await wrapper.get('#tab-knowledge').trigger('keydown', { key: 'End' })
    expect(wrapper.get('#tab-host').attributes('aria-selected')).toBe('true')
    await wrapper.get('#tab-host').trigger('keydown', { key: 'ArrowDown' })
    expect(wrapper.get('#tab-vision').attributes('aria-selected')).toBe('true')
    wrapper.unmount()
  })

  it('shows the selected filename and prevents concurrent image operations', async () => {
    let finish
    apiMock.analyzeImage.mockReturnValue(new Promise(resolve => { finish = resolve }))
    const wrapper = mountCapabilityCenter()
    const file = new File(['fixture'], 'layout.png', { type: 'image/png' })
    const input = wrapper.get('input[type="file"]')
    Object.defineProperty(input.element, 'files', { value: [file] })
    await input.trigger('change')
    expect(wrapper.get('.drop-zone').text()).toContain('layout.png')
    await wrapper.get('.actions button').trigger('click')
    expect(apiMock.analyzeImage).toHaveBeenCalledOnce()
    expect(apiMock.analyzeImage).toHaveBeenCalledWith(
      file,
      '请详细描述这张图片的内容',
      undefined,
      'user-token'
    )
    expect(wrapper.findAll('.actions button').every(button => button.element.disabled)).toBe(true)
    finish({ description: '图片处理完成' })
    await flushPromises()
    expect(wrapper.get('pre').text()).toContain('图片处理完成')
    expect(wrapper.get('.actions button').element.disabled).toBe(false)
    wrapper.unmount()
  })

  it('explains why the vision and sandbox actions are disabled', async () => {
    const wrapper = mountCapabilityCenter()

    expect(wrapper.text()).toContain('请先选择一张图片')

    await openTab(wrapper, '代码沙箱')
    expect(wrapper.text()).toContain('请先输入要执行的代码')
    expect(wrapper.get('.actions button').element.disabled).toBe(true)
    wrapper.unmount()
  })

  it('shows an inline error instead of crashing when a knowledge upload fails', async () => {
    apiMock.uploadKnowledge.mockRejectedValue(
      new Error('文档向量化失败，请稍后重试')
    )
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '知识库')
    const file = new File(['中文测试'], 'note.txt', { type: 'text/plain' })
    const input = wrapper.get('input[type="file"]')
    Object.defineProperty(input.element, 'files', { value: [file], configurable: true })
    await input.trigger('change')
    await flushPromises()

    expect(wrapper.text()).toContain('文档向量化失败，请稍后重试')
    expect(wrapper.find('.panel').exists()).toBe(true)
    // 失败记录也会落库，刷新一次列表才能把失败原因展示出来。
    expect(apiMock.listKnowledgeDocs).toHaveBeenCalledTimes(2)
    wrapper.unmount()
  })

  it('lists failed documents with their error message after an upload fails', async () => {
    apiMock.uploadKnowledge.mockRejectedValue(new Error('文本向量化服务未配置'))
    apiMock.listKnowledgeDocs
      .mockResolvedValueOnce([])
      .mockResolvedValueOnce([
        {
          id: 9,
          filename: 'kb.txt',
          chunk_count: 0,
          status: 'failed',
          error_message: '文本向量化服务未配置：请先在「设置 → API Key 管理」中添加 SiliconFlow Key'
        }
      ])
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '知识库')
    const file = new File(['中文测试'], 'kb.txt', { type: 'text/plain' })
    const input = wrapper.get('input[type="file"]')
    Object.defineProperty(input.element, 'files', { value: [file], configurable: true })
    await input.trigger('change')
    await flushPromises()

    expect(apiMock.listKnowledgeDocs).toHaveBeenCalledTimes(2)
    expect(wrapper.text()).toContain('kb.txt')
    expect(wrapper.text()).toContain('SiliconFlow')
    expect(wrapper.find('.doc-error').text()).toContain('API Key')
    wrapper.unmount()
  })

  it('retries failed knowledge documents', async () => {
    apiMock.listKnowledgeDocs.mockResolvedValue([
      {
        id: 'doc-failed',
        filename: 'empty.txt',
        chunk_count: 0,
        status: 'failed',
        error_message: '文档内容为空或无法解析'
      }
    ])
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '知识库')
    const retry = wrapper.findAll('button').find(button => button.text() === '重试')
    await retry.trigger('click')
    await flushPromises()

    expect(apiMock.retryKnowledgeDoc).toHaveBeenCalledWith('doc-failed')
    expect(apiMock.listKnowledgeDocs).toHaveBeenCalledTimes(2)
    wrapper.unmount()
  })

  it('passes the selected sandbox timeout to execution', async () => {
    apiMock.executeCode.mockResolvedValue({ success: true, output: 'ok' })
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '代码沙箱')
    await wrapper.get('textarea[aria-label="要执行的代码"]').setValue("print('ok')")
    await wrapper.get('select[aria-label="执行超时时间"]').setValue('20')
    await wrapper.get('.actions button').trigger('click')
    await flushPromises()

    expect(apiMock.executeCode).toHaveBeenCalledWith("print('ok')", 'python', 20)
    wrapper.unmount()
  })

  it('renders sandbox results as labeled sections instead of raw JSON', async () => {
    apiMock.executeCode.mockResolvedValue({
      success: true,
      output: '2\nqa\n',
      error: '',
      exit_code: 0,
      execution_time: 0.24,
      language: 'python'
    })
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '代码沙箱')
    await wrapper.get('textarea[aria-label="要执行的代码"]').setValue("print('qa')")
    await wrapper.get('.actions button').trigger('click')
    await flushPromises()

    expect(wrapper.get('.sandbox-status').text()).toBe('执行成功')
    expect(wrapper.findAll('.sandbox-metrics dd').map(item => item.text())).toEqual([
      '0',
      '0.24 秒',
      'Python'
    ])
    expect(wrapper.get('.result-text-block pre').element.textContent).toBe('2\nqa\n')
    expect(wrapper.get('.result-text-block').element.open).toBe(true)
    expect(wrapper.text()).not.toContain('"exit_code"')
    wrapper.unmount()
  })

  it('shows timeout errors and exit code in the sandbox result sections', async () => {
    apiMock.executeCode.mockResolvedValue({
      success: false,
      output: '',
      error: '执行超时（超过 5 秒）',
      exit_code: -1,
      execution_time: 5.02,
      language: 'python'
    })
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '代码沙箱')
    await wrapper.get('textarea[aria-label="要执行的代码"]').setValue('while True: pass')
    await wrapper.get('select[aria-label="执行超时时间"]').setValue('5')
    await wrapper.get('.actions button').trigger('click')
    await flushPromises()

    expect(wrapper.get('.sandbox-status').text()).toBe('执行失败')
    expect(wrapper.findAll('.sandbox-metrics dd')[0].text()).toBe('-1')
    expect(wrapper.text()).toContain('无标准输出')
    expect(wrapper.get('.error-output pre').text()).toContain('执行超时')
    wrapper.unmount()
  })

  it('collapses long sandbox output by default', async () => {
    apiMock.executeCode.mockResolvedValue({
      success: true,
      output: 'line\n'.repeat(300),
      error: '',
      exit_code: 0,
      execution_time: 0.1,
      language: 'python'
    })
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '代码沙箱')
    await wrapper.get('textarea[aria-label="要执行的代码"]').setValue("print('many')")
    await wrapper.get('.actions button').trigger('click')
    await flushPromises()

    const details = wrapper.get('.result-text-block')
    expect(details.element.open).toBe(false)
    expect(details.get('summary').text()).toContain('展开 / 收起输出')
    wrapper.unmount()
  })

  it('keeps the knowledge panel usable when search fails', async () => {
    apiMock.aicloud.searchKnowledge.mockRejectedValue(new Error('搜索服务不可用'))
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '知识库')
    await wrapper.get('input[aria-label="搜索知识库内容"]').setValue('测试')
    await wrapper.get('.search-form').trigger('submit')
    await flushPromises()

    expect(wrapper.text()).toContain('搜索服务不可用')
    expect(wrapper.find('.search-results').exists()).toBe(false)
    expect(wrapper.find('input[aria-label="搜索知识库内容"]').exists()).toBe(true)
    wrapper.unmount()
  })

  it('shows a searching status while the knowledge request is in flight', async () => {
    let resolveSearch
    apiMock.aicloud.searchKnowledge.mockReturnValue(new Promise(resolve => {
      resolveSearch = resolve
    }))
    const wrapper = mountCapabilityCenter()

    await openTab(wrapper, '知识库')
    await wrapper.get('input[aria-label="搜索知识库内容"]').setValue('测试')
    await wrapper.get('.search-form').trigger('submit')
    await flushPromises()

    expect(wrapper.text()).toContain('正在检索知识库...')
    expect(wrapper.get('.search-form button').attributes('disabled')).toBeDefined()

    resolveSearch({ results: [] })
    await flushPromises()
    expect(wrapper.text()).toContain('未找到相关内容')
    wrapper.unmount()
  })
})
