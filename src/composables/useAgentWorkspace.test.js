import { ref } from 'vue'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { ElMessage } from 'element-plus'
import { useAgentWorkspace } from './useAgentWorkspace'

function makeWorkspace(files = []) {
  return useAgentWorkspace({
    session: {},
    files: {
      generatedFiles: files,
      selectedFile: files[0] || null
    }
  })
}

describe('Agent 文件版本与差异操作兼容 reactive 调用', () => {
  beforeEach(() => {
    vi.spyOn(ElMessage, 'success').mockImplementation(() => {})
    vi.spyOn(ElMessage, 'error').mockImplementation(() => {})
  })

  afterEach(() => {
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })

  it('保存版本时接受已解包的 fileVersions 和会话 ID', () => {
    const file = { path: 'main.py', content: 'print(1)' }
    const workspace = makeWorkspace([file])
    const versions = {}
    const setItem = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {})

    expect(() => workspace.saveFileVersion('main.py', versions, 'session-1')).not.toThrow()

    expect(versions['main.py']).toHaveLength(1)
    expect(versions['main.py'][0].content).toBe('print(1)')
    expect(setItem).toHaveBeenCalledWith(
      'file_versions_session-1',
      expect.any(String)
    )
    setItem.mockRestore()
  })

  it('保存版本时接受工作台实际传入的 ref 状态', () => {
    const file = { path: 'main.py', content: 'print(1)' }
    const generatedFiles = ref([file])
    const selectedFile = ref(file)
    const workspace = useAgentWorkspace({
      session: {},
      files: { generatedFiles, selectedFile },
    })
    const fileVersions = ref({})
    const sessionId = ref('session-1')
    const setItem = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {})

    expect(() => workspace.saveFileVersion('main.py', fileVersions, sessionId)).not.toThrow()

    expect(fileVersions.value['main.py']).toHaveLength(1)
    expect(fileVersions.value['main.py'][0].content).toBe('print(1)')
    setItem.mockRestore()
  })

  it('复制文件内容时从 ref 中读取当前文件', async () => {
    const file = { path: 'main.py', content: 'print(1)' }
    const workspace = useAgentWorkspace({
      session: {},
      files: { generatedFiles: ref([file]), selectedFile: ref(file) },
    })
    const writeText = vi.fn().mockResolvedValue(undefined)
    vi.stubGlobal('navigator', { clipboard: { writeText } })

    await workspace.copyFileContent()

    expect(writeText).toHaveBeenCalledWith('print(1)')
  })

  it('展示文件差异时使用回调写入弹层状态', () => {
    const workspace = makeWorkspace([{ path: 'main.py', content: 'print(1)' }])
    const diffs = [{ path: 'main.py', oldContent: '', newContent: 'print(1)' }]
    let selectedDiff = null
    let modalOpen = false

    workspace.showFileDiff(
      diffs,
      'main.py',
      (value) => { modalOpen = value },
      (value) => { selectedDiff = value },
    )

    expect(modalOpen).toBe(true)
    expect(selectedDiff).toEqual(diffs[0])
  })

  it('恢复版本时接受已解包的数组和文件对象', () => {
    const file = { path: 'main.py', content: 'print(2)' }
    const workspace = makeWorkspace([file])
    const versions = { 'main.py': [{ content: 'print(1)' }] }
    const selectedFile = file
    let modalOpen = true
    const setItem = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {})

    workspace.restoreVersion(
      'main.py',
      0,
      versions,
      'session-1',
      [file],
      selectedFile,
      (value) => { modalOpen = value },
    )

    expect(file.content).toBe('print(1)')
    expect(selectedFile.content).toBe('print(1)')
    expect(modalOpen).toBe(false)
    expect(versions['main.py']).toHaveLength(2)
    setItem.mockRestore()
  })
})
