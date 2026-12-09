import { flushPromises, mount } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const apiMock = vi.hoisted(() => ({
  request: vi.fn(),
  cancelTask: vi.fn(),
  retryTask: vi.fn()
}))

vi.mock('@/utils/api/index', () => ({ api: apiMock }))
vi.mock('element-plus', () => ({
  ElMessage: { error: vi.fn(), success: vi.fn() },
  ElMessageBox: { confirm: vi.fn() }
}))

import TaskQueue from './TaskQueue.vue'

function jsonResponse(data, ok = true) {
  return { ok, status: ok ? 200 : 500, json: vi.fn().mockResolvedValue(data) }
}

function task(overrides = {}) {
  return {
    task_id: '9840c7b1-1234-5678-9abc-def012345678',
    task_type: 'ppt_generation',
    status: 'success',
    progress: 100,
    progress_message: 'PPT 生成完成',
    title: '季度经营复盘',
    created_at: new Date().toISOString(),
    ...overrides
  }
}

function mountQueue() {
  return mount(TaskQueue, { props: { visible: true } })
}

describe('TaskQueue 统计与列表口径', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    apiMock.request.mockResolvedValue(jsonResponse({ total: 0, tasks: [] }))
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  it('把后端 success 状态计入已完成，并显示中文状态', async () => {
    apiMock.request.mockResolvedValue(jsonResponse({ total: 1, tasks: [task()] }))
    const wrapper = mountQueue()
    await flushPromises()

    const cards = wrapper.findAll('.status-card')
    expect(cards[2].find('.status-value').text()).toBe('1')
    expect(wrapper.get('.task-status').text()).toBe('已完成')
    expect(wrapper.get('.status-scope').text()).toContain('共 1 条')
    wrapper.unmount()
  })

  it('接口失败时显示错误与重试按钮，避免空白列表误导为无任务', async () => {
    apiMock.request.mockResolvedValue(jsonResponse({}, false))
    const wrapper = mountQueue()
    await flushPromises()

    expect(wrapper.get('[role="alert"]').text()).toContain('任务列表加载失败')
    expect(wrapper.get('.retry-btn').exists()).toBe(true)
    wrapper.unmount()
  })

  it('总数超过加载上限时提示统计范围', async () => {
    apiMock.request.mockResolvedValue(jsonResponse({ total: 120, tasks: [task()] }))
    const wrapper = mountQueue()
    await flushPromises()

    expect(wrapper.get('.status-scope').text()).toContain('共 120 条')
    expect(wrapper.get('.status-scope').text()).toContain('统计最近 1 条')
    wrapper.unmount()
  })

  it('主标题展示任务主题，uuid 降级为副行', async () => {
    apiMock.request.mockResolvedValue(jsonResponse({ total: 1, tasks: [task()] }))
    const wrapper = mountQueue()
    await flushPromises()

    expect(wrapper.get('.task-title').text()).toContain('PPT 生成')
    expect(wrapper.get('.task-title').text()).toContain('季度经营复盘')
    expect(wrapper.get('.task-subline .task-id').text()).toContain('9840c7b1')
    wrapper.unmount()
  })

  it('超过 10 分钟的 pending 任务标记为超时并可重试', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    vi.setSystemTime(new Date('2026-11-24T12:00:00Z'))
    apiMock.request.mockResolvedValue(jsonResponse({
      total: 1,
      tasks: [task({
        task_type: 'code_generate',
        status: 'pending',
        progress: 0,
        progress_message: null,
        title: '',
        created_at: '2026-11-24T03:00:00Z'
      })]
    }))
    const wrapper = mountQueue()
    await flushPromises()

    const cards = wrapper.findAll('.status-card')
    expect(cards[4].find('.status-label').text()).toBe('等待超时')
    expect(cards[4].find('.status-value').text()).toBe('1')
    expect(wrapper.get('.task-status').text()).toBe('等待超时')
    expect(wrapper.get('.task-message').text()).toContain('等待超时')
    expect(wrapper.find('.action-btn.retry').exists()).toBe(true)
    wrapper.unmount()
  })

  it('后端返回 timeout 状态时归入等待超时且可重试', async () => {
    apiMock.request.mockResolvedValue(jsonResponse({
      total: 1,
      tasks: [task({
        status: 'timeout',
        progress: 0,
        progress_message: null,
        error_message: '任务等待超时（超过 10 分钟未执行），请重试'
      })]
    }))
    const wrapper = mountQueue()
    await flushPromises()

    const cards = wrapper.findAll('.status-card')
    expect(cards[4].find('.status-value').text()).toBe('1')
    expect(wrapper.get('.task-status').text()).toBe('等待超时')
    expect(wrapper.get('.task-message').text()).toContain('任务等待超时')
    expect(wrapper.find('.action-btn.retry').exists()).toBe(true)
    wrapper.unmount()
  })

  it('失败任务无进度文案时回落到后端错误原因', async () => {
    apiMock.request.mockResolvedValue(jsonResponse({
      total: 1,
      tasks: [task({
        status: 'failed',
        progress: 0,
        progress_message: null,
        error_message: '任务等待超时（超过 10 分钟未执行），请重试'
      })]
    }))
    const wrapper = mountQueue()
    await flushPromises()

    expect(wrapper.get('.task-message').text()).toContain('任务等待超时')
    wrapper.unmount()
  })

  it('10 分钟内的 pending 任务仍显示等待中并可取消', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    vi.setSystemTime(new Date('2026-11-24T12:00:00Z'))
    apiMock.request.mockResolvedValue(jsonResponse({
      total: 1,
      tasks: [task({
        status: 'pending',
        progress: 0,
        progress_message: null,
        created_at: '2026-11-24T11:55:00Z'
      })]
    }))
    const wrapper = mountQueue()
    await flushPromises()

    expect(wrapper.get('.task-status').text()).toBe('等待中')
    expect(wrapper.find('.action-btn.cancel').exists()).toBe(true)
    expect(wrapper.find('.action-btn.retry').exists()).toBe(false)
    wrapper.unmount()
  })

  it('弹窗提供 dialog 语义与可聚焦的关闭入口', async () => {
    const wrapper = mountQueue()
    await flushPromises()

    const dialog = wrapper.get('.task-queue-window')
    expect(dialog.attributes('role')).toBe('dialog')
    expect(dialog.attributes('aria-modal')).toBe('true')
    expect(dialog.attributes('aria-labelledby')).toBe('task-queue-title')
    expect(wrapper.get('#task-queue-title').text()).toBe('任务队列')
    expect(wrapper.get('.icon-btn').attributes('aria-label')).toBe('关闭任务队列')
    wrapper.unmount()
  })

  it('按任务类型、状态和关键词筛选列表', async () => {
    apiMock.request.mockResolvedValue(jsonResponse({
      total: 3,
      tasks: [
        task({ task_id: 'ppt-success-001', task_type: 'ppt_generation', status: 'success' }),
        task({
          task_id: 'code-failed-002',
          task_type: 'code_generate',
          status: 'failed',
          title: '接口验证'
        }),
        task({ task_id: 'code-success-003', task_type: 'code_generate', status: 'success' })
      ]
    }))
    const wrapper = mountQueue()
    await flushPromises()

    const selects = wrapper.findAll('.task-filter-select')
    await selects[0].setValue('code_generate')
    expect(wrapper.findAll('.task-item')).toHaveLength(2)

    await selects[1].setValue('failed')
    expect(wrapper.findAll('.task-item')).toHaveLength(1)
    expect(wrapper.get('.task-title').text()).toContain('接口验证')

    await wrapper.get('.task-search-input').setValue('ppt')
    expect(wrapper.get('.empty-state').text()).toContain('没有匹配的任务')

    await wrapper.get('.empty-state .retry-btn').trigger('click')
    expect(wrapper.findAll('.task-item')).toHaveLength(3)
    expect(selects[0].element.value).toBe('')
    expect(selects[1].element.value).toBe('')
    wrapper.unmount()
  })

  it('任务超过 10 条时分页显示并可切换页码', async () => {
    apiMock.request.mockResolvedValue(jsonResponse({
      total: 12,
      tasks: Array.from({ length: 12 }, (_, index) =>
        task({ task_id: `paged-task-${index + 1}`, title: `分页任务 ${index + 1}` })
      )
    }))
    const wrapper = mountQueue()
    await flushPromises()

    expect(wrapper.findAll('.task-item')).toHaveLength(10)
    expect(wrapper.get('.pagination-info').text()).toBe('第 1 / 2 页')

    const buttons = wrapper.findAll('.pagination-btn')
    expect(buttons[0].attributes('disabled')).toBeDefined()
    await buttons[1].trigger('click')

    expect(wrapper.findAll('.task-item')).toHaveLength(2)
    expect(wrapper.get('.pagination-info').text()).toBe('第 2 / 2 页')
    expect(buttons[1].attributes('disabled')).toBeDefined()
    wrapper.unmount()
  })
})
