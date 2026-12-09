import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { createPinia, setActivePinia } from 'pinia'
import { useAgentSessionStore } from './agentSession'

describe('agent session store', () => {
  beforeEach(() => {
    localStorage.clear()
    setActivePinia(createPinia())
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  it('persists and restores a complete session snapshot', () => {
    const store = useAgentSessionStore()
    const sessionId = store.createNewSession({ generatedFiles: [{ path: 'a.js', content: '1' }] })
    store.projectPrompt = 'update the project'
    store.saveSessionState({ logs: [{ message: 'done' }], workflowStages: [{ id: 'build' }] })

    store.projectPrompt = ''
    const context = {
      _generation: {},
      _workspace: {},
      _files: {}
    }
    expect(store.switchSession(sessionId, context)).toBe(true)
    expect(store.projectPrompt).toBe('update the project')
    expect(context._files.generatedFiles).toEqual([{ path: 'a.js', content: '1' }])
    expect(context._workspace.logs).toEqual([{ message: 'done' }])
    expect(context._generation.workflowStages).toEqual([{ id: 'build' }])
  })

  it('converts backend model context into a restorable frontend snapshot', () => {
    const store = useAgentSessionStore()
    store.applyModelContext({
      config_version: '3.1',
      current_model: 'model-a',
      current_agent: 'architect',
      roles: { architect: 'model-a' },
      assignments: {
        architect: { model: 'model-a', calls: 2, success_rate: 95 }
      },
      fallback_history: [{ from_model: 'model-b', to_model: 'model-a' }]
    }, 4)

    expect(store.modelAssignments.architect).toEqual({
      model: 'model-a', calls: 2, successRate: 95
    })
    expect(store.getModelContextSnapshot()).toMatchObject({
      config_version: '3.1',
      current_model: 'model-a',
      current_agent: 'architect',
      expected_revision: 4,
      assignments: {
        architect: { model: 'model-a', calls: 2, success_rate: 95 }
      }
    })
  })

  it('retains explicit null model fields from the backend', () => {
    const store = useAgentSessionStore()
    store.currentModel = 'model-a'
    store.currentAgent = 'architect'

    store.applyModelContext({
      current_model: null,
      current_agent: null,
      assignments: {}
    }, 2)

    expect(store.currentModel).toBeNull()
    expect(store.currentAgent).toBeNull()
    expect(store.modelContextRevision).toBe(2)
  })

  it('normalizes legacy python object reprs for current_agent', () => {
    const store = useAgentSessionStore()

    store.applyModelContext({
      current_agent: '<app.agent.backend_engineer.BackendEngineer object at 0x7f00>',
      assignments: {}
    }, 3)

    expect(store.currentAgent).toBe('BackendEngineer')
  })

  it('filters underscore-prefixed store references out of persistence', () => {
    const store = useAgentSessionStore()
    const sessionId = store.createNewSession({ prompt: 'filter' })
    const context = { _generation: {}, _workspace: {}, _files: {} }

    // 切换前保存传整份快照（含 store 引用），持久化层须剥离下划线前缀键
    store.saveSessionState({
      _generation: { huge: 'store instance' },
      logs: [{ message: 'kept' }],
      generatedFiles: [{ path: 'a.py' }]
    })

    const persisted = JSON.parse(localStorage.getItem('agent_project_sessions'))
    const saved = persisted.find((s) => s.id === sessionId)
    expect(saved.logs).toEqual([{ message: 'kept' }])
    expect(saved._generation).toBeUndefined()
    expect(saved.filesCount).toBe(1)
    expect(context).toBeDefined()
  })

  it('describes the real input affordances in the placeholder', () => {
    const store = useAgentSessionStore()

    // 模板区已下线，空态占位文案不应再引导用户去点击不存在的“快速模板”
    expect(store.getPlaceholder(false)).toContain('描述项目')
    expect(store.getPlaceholder(false)).toContain('待办清单网页')
    expect(store.getPlaceholder(false)).not.toContain('快速模板')
    expect(store.getPlaceholder(true)).toContain('描述修改内容')
  })

  it('keeps overall progress monotonic when new stages appear', () => {
    const store = useAgentSessionStore()
    store.resetStages()
    store.updateStageStatus('analyzing', 'running', 50)
    const first = store.getOverallProgress()

    // 新阶段以 0% 出现时，旧的平均值算法会从 50% 掉到 25%。
    store.ensureStage('generating', '生成代码')
    expect(store.getOverallProgress()).toBeGreaterThanOrEqual(first)

    store.updateStageStatus('analyzing', 'completed', 100)
    expect(store.getOverallProgress()).toBeGreaterThanOrEqual(first)
  })

  it('does not let a stage progress regress below its own high water mark', () => {
    const store = useAgentSessionStore()
    store.resetStages()
    store.updateStageStatus('generating', 'running', 60)
    store.updateStageStatus('generating', 'running', 10)

    expect(store.workflowStages[0].progress).toBe(60)
  })

  it('merges backend sessions without dropping local snapshots', () => {
    const store = useAgentSessionStore()
    store.resetStages()
    const localId = store.createNewSession({ prompt: '本地会话' })

    store.mergeRemoteSessions([
      { session_id: localId, requirement: '后端同名会话', status: 'running', files_generated: 3, reconnectable: true },
      { session_id: 'remote-1', requirement: '远端会话', status: 'completed', files_generated: 2, output_dir: '2/remote-1' },
    ])

    const local = store.sessionHistory.find(item => item.id === localId)
    expect(local.prompt).toBe('本地会话')
    expect(local.reconnectable).toBe(true)
    const remote = store.sessionHistory.find(item => item.id === 'remote-1')
    expect(remote).toMatchObject({ prompt: '远端会话', filesCount: 2, outputDir: '2/remote-1', remote: true })
  })

  it('restores a completed remote session at 100% with its real duration', () => {
    const store = useAgentSessionStore()
    store.mergeRemoteSessions([{
      session_id: 'remote-done',
      requirement: '生成 hello.py',
      status: 'completed',
      files_generated: 1,
      output_dir: '2/remote-done',
      created_at: '2026-11-26T00:00:00+00:00',
      updated_at: '2026-11-26T00:08:00+00:00'
    }])

    const context = { _generation: {}, _workspace: {}, _files: {} }
    expect(store.switchSession('remote-done', context)).toBe(true)

    // 远端会话没有本地阶段快照，恢复后仍应显示已完成 100%，而不是 初始化 0%。
    expect(store.getOverallProgress()).toBe(100)
    expect(store.currentPhase).toBe('generation_complete')
    const entry = store.sessionHistory.find(item => item.id === 'remote-done')
    expect(entry.durationMs).toBe(8 * 60 * 1000)
  })

  it('keeps in-progress remote sessions at their aggregate progress', () => {
    const store = useAgentSessionStore()
    store.mergeRemoteSessions([{
      session_id: 'remote-running', requirement: '生成中', status: 'running', files_generated: 1
    }])

    const context = { _generation: {}, _workspace: {}, _files: {} }
    store.switchSession('remote-running', context)

    expect(store.getOverallProgress()).toBe(0)
  })

  it('uses completed_at instead of later activity for terminal duration', () => {
    const store = useAgentSessionStore()
    store.mergeRemoteSessions([{
      session_id: 'remote-pinned',
      requirement: '生成 hello.py',
      status: 'completed',
      files_generated: 1,
      created_at: '2026-11-26T00:00:00+00:00',
      updated_at: '2026-11-27T12:00:00+00:00',
      completed_at: '2026-11-26T00:08:00+00:00'
    }])

    const entry = store.sessionHistory.find(item => item.id === 'remote-pinned')
    expect(entry.durationMs).toBe(8 * 60 * 1000)
    expect(entry.timestamp).toBe(Date.parse('2026-11-26T00:08:00+00:00'))
  })

  it('uses backend weighted progress instead of stage-average jumps', () => {
    const store = useAgentSessionStore()
    store.resetStages()
    store.updateStageStatus('generating', 'running', 20)

    // 阶段平均只能显示 20%；后端文件级进度可以连续推进到 60%。
    store.recordBackendProgress(60)

    expect(store.getOverallProgress()).toBe(60)
    store.recordBackendProgress(40)
    expect(store.getOverallProgress()).toBe(60)
  })

  it('estimates ETA from recent weighted progress instead of global elapsed', () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date('2026-11-27T00:00:00Z'))
    const store = useAgentSessionStore()
    store.resetStages()
    store.startTime = Date.now() - 600000

    store.recordBackendProgress(40)
    vi.advanceTimersByTime(30000)
    store.recordBackendProgress(50)

    // 30 秒涨 10%，剩余 50% 约需 150 秒（向上取整为 3 分钟）；
    // 全程平均会给出约 10 分钟。
    expect(store.getETA()).toBe('3分钟')
  })
})
