import { flushPromises, mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const apiMock = vi.hoisted(() => ({
  listWorkflowHistory: vi.fn(),
  getWorkflowHistoryDetail: vi.fn(),
  exportWorkflow: vi.fn(),
  importWorkflow: vi.fn()
}))

const messageMock = vi.hoisted(() => ({
  error: vi.fn(),
  success: vi.fn()
}))

vi.mock('@/utils/api/index', () => ({ api: apiMock }))
vi.mock('element-plus', () => ({
  ElMessage: messageMock,
  ElMessageBox: { confirm: vi.fn() }
}))

import Workflow from './Workflow.vue'

function mountWorkflow() {
  return mount(Workflow, {
    global: {
      mocks: { $router: { push: vi.fn() } }
    }
  })
}

function importFileInput(wrapper, payload) {
  const file = new File([JSON.stringify(payload)], 'workflow.json', { type: 'application/json' })
  const input = wrapper.get('input[type="file"]')
  Object.defineProperty(input.element, 'files', { value: [file], configurable: true })
  return input.trigger('change')
}

describe('Workflow 历史与导出的失败兜底', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    apiMock.listWorkflowHistory.mockResolvedValue({ items: [{ workflow_id: 'wf-1', status: 'completed' }] })
  })

  it('shows a failure state instead of throwing when loading history detail fails', async () => {
    apiMock.getWorkflowHistoryDetail.mockRejectedValue(new Error('历史详情不可用'))
    const wrapper = mountWorkflow()
    await flushPromises()

    await wrapper.get('.history-item').trigger('click')
    await flushPromises()

    expect(apiMock.getWorkflowHistoryDetail).toHaveBeenCalledWith('wf-1')
    expect(wrapper.text()).toContain('恢复历史工作流失败')
    expect(messageMock.error).toHaveBeenCalled()
    wrapper.unmount()
  })

  it('does not label a zero-success history record as completed', async () => {
    apiMock.listWorkflowHistory.mockResolvedValue({
      items: [{
        workflow_id: 'wf-zero',
        status: 'completed',
        result_summary: JSON.stringify({
          successful_nodes: 0,
          failed_nodes: 0,
          skipped_nodes: 2,
        }),
      }],
    })
    const wrapper = mountWorkflow()
    await flushPromises()

    expect(wrapper.get('.history-item').text()).toContain('已跳过')
    expect(wrapper.get('.history-item').text()).not.toContain('完成')
    wrapper.unmount()
  })

  it('reports export failures instead of throwing', async () => {
    apiMock.getWorkflowHistoryDetail.mockResolvedValue({
      status: 'completed',
      task_graph: { nodes: [{ id: 'n1', name: '检索', type: 'web_search' }] }
    })
    apiMock.exportWorkflow.mockRejectedValue(new Error('导出服务不可用'))
    const wrapper = mountWorkflow()
    await flushPromises()

    await wrapper.get('.history-item').trigger('click')
    await flushPromises()
    expect(wrapper.findAll('.canvas-node')).toHaveLength(1)

    const exportButton = wrapper.findAll('.export-btn').find(button => button.text().includes('导出'))
    await exportButton.trigger('click')
    await flushPromises()

    expect(messageMock.error).toHaveBeenCalledWith(expect.stringContaining('导出失败'))
    wrapper.unmount()
  })

  it('执行期间无节点时展示拆解提示而非静态占位', async () => {
    const wrapper = mountWorkflow()
    await flushPromises()
    const state = wrapper.vm.$.setupState

    expect(wrapper.get('.preview-placeholder').text()).toContain('输入需求后点击执行')

    state.executing = true
    await flushPromises()

    const text = wrapper.get('.preview-placeholder').text()
    expect(text).toContain('正在拆解需求')
    expect(text).not.toContain('输入需求后点击执行')
    wrapper.unmount()
  })

  it('节点执行失败时展示失败状态和错误原因', async () => {
    const wrapper = mountWorkflow()
    await flushPromises()
    const state = wrapper.vm.$.setupState

    state.handleWorkflowEvent({
      event: 'task_graph_generated',
      workflow_id: 'wf-failed',
      nodes: [{ id: 'n1', name: '写文件', type: 'file_processing' }]
    })
    state.handleWorkflowEvent({
      event: 'node_completed',
      node_id: 'n1',
      success: false,
      error: 'Invalid operation: create'
    })
    await flushPromises()

    expect(wrapper.get('.canvas-node-status').text()).toContain('失败')
    expect(wrapper.findAll('.node-error').map(item => item.text())).toContain(
      'Invalid operation: create'
    )
    wrapper.unmount()
  })

  it('renders nodes from an export wrapper file', async () => {
    apiMock.importWorkflow.mockResolvedValue({
      workflow_id: 'wf_wrapped', status: 'imported', node_count: 2,
      nodes: [
        { id: 'n1', type: 'llm_call', params: { prompt: 'a' } },
        { id: 'n2', type: 'llm_call', params: { prompt: 'b' } }
      ]
    })
    const wrapper = mountWorkflow()
    await flushPromises()

    await importFileInput(wrapper, {
      workflow_id: 'wf_wrapped',
      export_data: { workflow_id: 'wf_wrapped', nodes: [
        { id: 'n1', type: 'llm_call', params: { prompt: 'a' } },
        { id: 'n2', type: 'llm_call', params: { prompt: 'b' } }
      ] }
    })
    await flushPromises()

    expect(apiMock.importWorkflow).toHaveBeenCalledWith(expect.objectContaining({
      workflow_id: 'wf_wrapped'
    }))
    expect(wrapper.findAll('.canvas-node')).toHaveLength(2)
    expect(messageMock.success).toHaveBeenCalledWith('工作流导入成功')
    wrapper.unmount()
  })

  it('reports an error without POSTing when the file has no nodes', async () => {
    const wrapper = mountWorkflow()
    await flushPromises()

    await importFileInput(wrapper, { workflow_id: 'wf_empty', export_data: { workflow_id: 'wf_empty', nodes: [] } })
    await flushPromises()

    expect(apiMock.importWorkflow).not.toHaveBeenCalled()
    expect(messageMock.error).toHaveBeenCalledWith(expect.stringContaining('文件里没有节点'))
    expect(wrapper.findAll('.canvas-node')).toHaveLength(0)
    wrapper.unmount()
  })
})
