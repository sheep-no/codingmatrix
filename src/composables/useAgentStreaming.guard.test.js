import { beforeEach, describe, expect, it, vi } from 'vitest'

const apiKeyStoreMock = vi.hoisted(() => ({
  hasSiliconflowKey: false,
  hasGlmKey: false,
  ensureKeysLoaded: vi.fn()
}))

vi.mock('@/stores/apikey', () => ({
  useApiKeyStore: () => apiKeyStoreMock
}))
vi.mock('element-plus', () => ({
  ElMessage: { warning: vi.fn(), error: vi.fn() },
  ElMessageBox: { confirm: vi.fn() }
}))

import { useAgentStreaming } from './useAgentStreaming'

function createDeps() {
  return {
    projectApi: {},
    workspace: { addLog: vi.fn(), addDetail: vi.fn() },
    files: { generatedFiles: [] },
    generation: { isGenerating: false },
    session: {},
    taskFeedback: { fail: vi.fn(), start: vi.fn(), markDisconnected: vi.fn(), markConnected: vi.fn() }
  }
}

describe('useAgentStreaming API Key 守卫', () => {
  beforeEach(() => {
    apiKeyStoreMock.hasSiliconflowKey = false
    apiKeyStoreMock.hasGlmKey = false
    apiKeyStoreMock.ensureKeysLoaded.mockReset()
    apiKeyStoreMock.ensureKeysLoaded.mockResolvedValue(false)
  })

  it('sends a visible failure instead of silently swallowing when no key is available', async () => {
    const deps = createDeps()
    const streaming = useAgentStreaming(
      deps.projectApi, deps.workspace, deps.files, deps.generation, deps.session, deps.taskFeedback
    )

    await streaming.streamGenerate('', '')

    expect(apiKeyStoreMock.ensureKeysLoaded).toHaveBeenCalledOnce()
    expect(deps.taskFeedback.fail).toHaveBeenCalledWith(
      expect.stringContaining('API Key'),
      expect.objectContaining({ stage: '等待配置 API Key' })
    )
  })

  it('reconnects to the existing session instead of starting a new generation', async () => {
    apiKeyStoreMock.hasSiliconflowKey = true
    const deps = createDeps()
    deps.generation = { isGenerating: false, getOverallProgress: () => 42 }
    deps.session = { currentSessionId: 'sess-1', projectPrompt: '继续' }
    deps.taskFeedback = {
      fail: vi.fn(), start: vi.fn(), markDisconnected: vi.fn(), markConnected: vi.fn()
    }
    deps.projectApi = { generateProjectStream: vi.fn().mockResolvedValue({ body: { getReader: () => ({ read: vi.fn().mockResolvedValue({ done: true }) }) } }) }
    const streaming = useAgentStreaming(
      deps.projectApi, deps.workspace, deps.files, deps.generation, deps.session, deps.taskFeedback
    )

    await streaming.resumeStream()

    expect(deps.projectApi.generateProjectStream).toHaveBeenCalledWith(
      expect.objectContaining({ session_id: 'sess-1', is_resume: true })
    )
    expect(deps.taskFeedback.markConnected).toHaveBeenCalled()
  })
})
