import { beforeEach, describe, expect, it, vi } from 'vitest'
import { reactive } from 'vue'

const apiKeyStoreMock = vi.hoisted(() => ({
  hasSiliconflowKey: true,
  hasGlmKey: true,
  ensureKeysLoaded: vi.fn(),
  preferredAgentKey: null,
}))

vi.mock('@/stores/apikey', () => ({
  useApiKeyStore: () => apiKeyStoreMock,
}))
vi.mock('element-plus', () => ({
  ElMessage: { warning: vi.fn(), error: vi.fn(), success: vi.fn() },
  ElMessageBox: { confirm: vi.fn() },
}))

import { useAgentStreaming } from './useAgentStreaming'

function createDeps() {
  const workspace = reactive({
    addLog: vi.fn(),
    addDetail: vi.fn(),
    logs: [],
    thinkingMessages: [],
    toolEvents: [],
    currentAgent: '',
    currentModel: '',
    currentProjectPath: null,
    validationResults: null,
    performanceMetrics: null,
    costData: null,
  })
  const files = reactive({ generatedFiles: [] })
  const generation = reactive({
    isGenerating: true,
    currentPhase: null,
    workflowStages: [],
    ensureStage: vi.fn(),
    updateStageStatus: vi.fn(),
    recordBackendProgress: vi.fn(),
    getOverallProgress: () => 100,
  })
  const session = reactive({ currentSessionId: 'sess-1' })
  const taskFeedback = {
    complete: vi.fn(),
    fail: vi.fn(),
    update: vi.fn(),
    start: vi.fn(),
  }
  const streaming = useAgentStreaming({}, workspace, files, generation, session, taskFeedback)
  return { workspace, files, generation, session, taskFeedback, streaming }
}

describe('useAgentStreaming done event', () => {
  beforeEach(() => {
    vi.clearAllMocks()
  })

  it('reports validation failure instead of claiming generation completed', () => {
    const { workspace, taskFeedback, streaming } = createDeps()
    streaming.handleSseMessage({
      type: 'validation_results',
      passed: false,
      static_passed: false,
      status: 'failed',
      runtime_verified: false,
      issues: ['跨文件引用: test_hello.py 访问了 hello 未导出的属性'],
      checks: [],
    })

    streaming.handleSseMessage({
      type: 'done',
      data: { success: true, total_files_created: 2, files: [] },
    })

    expect(taskFeedback.fail).toHaveBeenCalled()
    expect(taskFeedback.complete).not.toHaveBeenCalled()
    expect(workspace.addLog).toHaveBeenCalledWith(
      'error',
      expect.stringContaining('验证未通过'),
    )
    expect(workspace.addLog).not.toHaveBeenCalledWith('success', '项目生成完成')
  })

  it('forwards backend weighted progress to the session store', () => {
    const { generation, streaming } = createDeps()

    streaming.handleSseMessage({
      type: 'progress',
      data: { step: 'generating_file', phase: 'generating_file', percentage: 50, overall_percentage: 62.5 },
    })

    expect(generation.recordBackendProgress).toHaveBeenCalledWith(62.5)
  })

  it('marks done as failed when the result carries success=false', () => {
    const { workspace, taskFeedback, streaming } = createDeps()

    streaming.handleSseMessage({
      type: 'done',
      data: { success: false, error_message: '项目验证未通过: boom' },
    })

    expect(taskFeedback.fail).toHaveBeenCalledWith(
      '项目验证未通过: boom',
      expect.objectContaining({ progress: 100 }),
    )
    expect(workspace.addLog).not.toHaveBeenCalledWith('success', '项目生成完成')
  })

  it('completes normally when validation passes and result succeeds', () => {
    const { taskFeedback, streaming } = createDeps()
    streaming.handleSseMessage({
      type: 'validation_results',
      passed: true,
      static_passed: true,
      status: 'passed',
      runtime_verified: true,
      issues: [],
      checks: [],
    })

    streaming.handleSseMessage({
      type: 'done',
      data: { success: true, total_files_created: 1, files: [] },
    })

    expect(taskFeedback.complete).toHaveBeenCalled()
    expect(taskFeedback.fail).not.toHaveBeenCalled()
  })

  it('completes when static validation passes and runtime tests are delegated', () => {
    const { workspace, taskFeedback, streaming } = createDeps()
    streaming.handleSseMessage({
      type: 'validation_results',
      passed: false,
      static_passed: true,
      status: 'partial',
      runtime_verified: false,
      issues: [],
      checks: [],
    })

    streaming.handleSseMessage({
      type: 'done',
      data: { success: true, total_files_created: 1, files: [] },
    })

    expect(taskFeedback.complete).toHaveBeenCalled()
    expect(taskFeedback.fail).not.toHaveBeenCalled()
    expect(workspace.addLog).toHaveBeenCalledWith(
      'warning',
      '项目生成完成，静态校验通过；运行时测试未执行',
    )
    expect(workspace.addLog).not.toHaveBeenCalledWith('success', '项目生成完成')
  })

  it('uses done validation status when no validation event arrived', () => {
    const { workspace, taskFeedback, streaming } = createDeps()

    streaming.handleSseMessage({
      type: 'done',
      data: {
        success: false,
        validation_pending: true,
        validation: { status: 'partial', passed: false },
        files: [],
      },
    })

    expect(taskFeedback.complete).toHaveBeenCalled()
    expect(taskFeedback.fail).not.toHaveBeenCalled()
    expect(workspace.addLog).toHaveBeenCalledWith(
      'warning',
      '项目生成完成，静态校验通过；运行时测试未执行',
    )
  })

  it('merges done files into the generated file list without duplicates', () => {
    const { files, streaming } = createDeps()
    files.generatedFiles.push({ path: 'hello.py', content: 'x' })

    streaming.handleSseMessage({
      type: 'done',
      data: {
        success: true,
        files: [
          { path: 'hello.py', size: 10 },
          { path: 'requirements.txt', size: 20, description: '依赖清单' },
        ],
      },
    })

    expect(files.generatedFiles.map(item => item.path)).toEqual([
      'hello.py',
      'requirements.txt',
    ])
    expect(files.generatedFiles[1].fileSizeHuman).toBe('20 B')
  })
})
