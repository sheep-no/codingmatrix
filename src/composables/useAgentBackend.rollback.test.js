import { createPinia, setActivePinia } from 'pinia'
import { beforeEach, describe, expect, it, vi } from 'vitest'

vi.mock('element-plus', () => ({
  ElMessage: { success: vi.fn(), error: vi.fn() },
  ElMessageBox: { confirm: vi.fn() }
}))

import { useAgentBackend } from './useAgentBackend'

function createBackend(projectApi, generatedFiles = []) {
  return useAgentBackend(
    projectApi,
    { addLog: vi.fn() },
    { generatedFiles: { value: generatedFiles }, selectedFile: { value: null } },
    { workflowStages: { value: [] } }
  )
}

describe('useAgentBackend 快照回滚（FRESCAN-58）', () => {
  beforeEach(() => {
    setActivePinia(createPinia())
  })

  it('把字符串标签传给客户端并关闭分支删除', async () => {
    const projectApi = {
      rollbackToSnapshot: vi.fn().mockResolvedValue({ success: true }),
      getSnapshots: vi.fn().mockResolvedValue({ snapshots: [] })
    }

    await createBackend(projectApi).rollbackToSnapshot('snapshot-v2', 'session-1')

    expect(projectApi.rollbackToSnapshot).toHaveBeenCalledWith(
      'session-1',
      'snapshot-v2',
      { deleteBranch: false }
    )
  })

  it('seeds an initial local version so version history is not empty', () => {
    localStorage.clear()
    const backend = createBackend({}, [
      { path: 'main.py', content: 'print("hello")' }
    ])

    expect(backend.ensureInitialFileVersions('session-1')).toBe(true)
    expect(backend.fileVersions['main.py'][0]).toMatchObject({
      content: 'print("hello")',
      label: 'v1',
      source: 'generated'
    })
    expect(JSON.parse(localStorage.getItem('file_versions_session-1'))['main.py']).toHaveLength(1)
  })
})
