// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { useTokenManager } from './tokenManager'

// 生成结构合法的 JWT，payload.exp 为未来时间
function makeAccessToken(expiresInSeconds = 3600) {
  const payload = { exp: Math.floor(Date.now() / 1000) + expiresInSeconds }
  const encoded = btoa(JSON.stringify(payload))
  return `header.${encoded}.signature`
}

describe('tokenManager.refreshAccessToken 并发去重', () => {
  let fetchMock

  beforeEach(() => {
    localStorage.clear()
    sessionStorage.clear()
    fetchMock = vi.fn(async (url) => {
      const target = String(url)
      if (target.includes('/csrf-token')) {
        return { ok: true, json: async () => ({ csrf_token: 'csrf' }) }
      }
      if (target.includes('/refresh')) {
        // 延迟返回，制造并发窗口
        await new Promise((resolve) => setTimeout(resolve, 10))
        return { ok: true, json: async () => ({ access_token: makeAccessToken() }) }
      }
      throw new Error(`unexpected fetch: ${target}`)
    })
    vi.stubGlobal('fetch', fetchMock)
  })

  afterEach(() => {
    vi.unstubAllGlobals()
  })

  function refreshCallCount() {
    return fetchMock.mock.calls.filter(([url]) => String(url).includes('/refresh')).length
  }

  it('并发调用只发出一次刷新请求', async () => {
    const tokenManager = useTokenManager()

    const results = await Promise.all([
      tokenManager.refreshAccessToken(),
      tokenManager.refreshAccessToken(),
      tokenManager.refreshAccessToken(),
    ])

    expect(refreshCallCount()).toBe(1)
    expect(results).toEqual([true, true, true])
  })

  it('刷新结束后可再次发起刷新', async () => {
    const tokenManager = useTokenManager()

    expect(await tokenManager.refreshAccessToken()).toBe(true)
    expect(await tokenManager.refreshAccessToken()).toBe(true)
    expect(refreshCallCount()).toBe(2)
  })

  it('即使 Cookie 已有 CSRF，也强制换取最新 token 再刷新', async () => {
    document.cookie = 'csrf_token=stale; path=/'
    const tokenManager = useTokenManager()

    expect(await tokenManager.refreshAccessToken()).toBe(true)
    expect(fetchMock.mock.calls.some(([url]) => String(url).includes('/csrf-token'))).toBe(true)
    const refreshCall = fetchMock.mock.calls.find(([url]) => String(url).includes('/refresh'))
    expect(refreshCall[1].headers['X-CSRF-Token']).toBe('csrf')
  })

  it('刷新返回 401 时静默清理并广播会话过期', async () => {
    fetchMock.mockImplementation(async (url) => {
      const target = String(url)
      if (target.includes('/csrf-token')) {
        return { ok: true, json: async () => ({ csrf_token: 'csrf' }) }
      }
      if (target.includes('/refresh')) {
        return { ok: false, status: 401, json: async () => ({}) }
      }
      throw new Error(`unexpected fetch: ${target}`)
    })
    const onExpired = vi.fn()
    window.addEventListener('session-expired', onExpired)

    const tokenManager = useTokenManager()
    expect(await tokenManager.refreshAccessToken()).toBe(false)
    expect(onExpired).toHaveBeenCalledTimes(1)

    window.removeEventListener('session-expired', onExpired)
  })

  it('刷新在途时登出，晚到的刷新结果不得写回 token', async () => {
    const tokenManager = useTokenManager()

    const refreshing = tokenManager.refreshAccessToken()
    tokenManager.clearToken()

    expect(await refreshing).toBe(false)
    expect(tokenManager.getToken()).toBeNull()
    expect(localStorage.getItem('access_token')).toBeNull()
    expect(sessionStorage.getItem('_token')).toBeNull()
  })

  it('刷新请求挂起时在超时后失败，且后续刷新可重新发起', async () => {
    vi.useFakeTimers()
    let hang = true
    fetchMock.mockImplementation(async (url) => {
      const target = String(url)
      if (target.includes('/csrf-token')) {
        return { ok: true, json: async () => ({ csrf_token: 'csrf' }) }
      }
      if (target.includes('/refresh')) {
        if (hang) return new Promise(() => {})
        return { ok: true, json: async () => ({ access_token: makeAccessToken() }) }
      }
      throw new Error(`unexpected fetch: ${target}`)
    })

    const tokenManager = useTokenManager()
    const pending = tokenManager.refreshAccessToken()
    await vi.advanceTimersByTimeAsync(7000)

    expect(await pending).toBe(false)
    expect(tokenManager.getToken()).toBeNull()

    hang = false
    expect(await tokenManager.refreshAccessToken()).toBe(true)
    vi.useRealTimers()
  })
})

describe('tokenManager 本地 token 恢复', () => {
  beforeEach(() => {
    localStorage.clear()
    sessionStorage.clear()
    useTokenManager().clearToken()
  })

  it('localStorage 中只有 JWT 时按 exp 恢复登录态和用户信息', () => {
    const payload = {
      exp: Math.floor(Date.now() / 1000) + 3600,
      username: 'token-user',
      permission_level: 'admin'
    }
    const token = `header.${btoa(JSON.stringify(payload))}.signature`
    localStorage.setItem('access_token', token)
    const tokenManager = useTokenManager()

    expect(tokenManager.getToken()).toBe(token)
    expect(tokenManager.isTokenValid()).toBe(true)
    expect(tokenManager.getTokenPayload()).toMatchObject({
      username: 'token-user',
      permission_level: 'admin'
    })
  })

  it('丢弃没有有效 exp 的 localStorage token', () => {
    localStorage.setItem('access_token', 'not-a-jwt')
    const tokenManager = useTokenManager()

    expect(tokenManager.getToken()).toBeNull()
    expect(localStorage.getItem('access_token')).toBeNull()
  })
})
