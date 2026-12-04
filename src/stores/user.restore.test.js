import { beforeEach, describe, expect, it, vi } from 'vitest'
import { createPinia, setActivePinia } from 'pinia'

const tokenState = vi.hoisted(() => ({
  token: null,
  payload: null,
  refresh: vi.fn()
}))

vi.mock('@/utils/tokenManager', () => ({
  useTokenManager: () => ({
    getToken: () => tokenState.token,
    isTokenValid: () => Boolean(tokenState.token),
    getTokenPayload: () => tokenState.payload,
    refreshAccessToken: tokenState.refresh,
    setToken: vi.fn(),
    clearToken: () => { tokenState.token = null }
  })
}))

vi.mock('@/stores/navigation', () => ({
  useNavigationStore: () => ({
    clearNavigationStorage: vi.fn(),
    hideAllTools: vi.fn()
  })
}))

import { useUserStore } from './user'

describe('restoreUser', () => {
  beforeEach(() => {
    localStorage.clear()
    tokenState.token = null
    tokenState.payload = null
    tokenState.refresh.mockReset()
    setActivePinia(createPinia())
  })

  it('restores an authenticated session from a valid access token', async () => {
    localStorage.setItem('username', 'tester')
    tokenState.token = 'valid-token'
    const userStore = useUserStore()

    await expect(userStore.restoreUser()).resolves.toBe(true)
    expect(userStore.isLoggedIn).toBe(true)
    expect(tokenState.refresh).not.toHaveBeenCalled()
  })

  it('waits for token refresh before reporting the session as restored', async () => {
    localStorage.setItem('username', 'tester')
    tokenState.refresh.mockImplementation(async () => {
      tokenState.token = 'refreshed-token'
      return true
    })
    const userStore = useUserStore()

    await expect(userStore.restoreUser()).resolves.toBe(true)
    expect(userStore.isLoggedIn).toBe(true)
  })

  it('匿名首屏没有会话线索时不发起刷新请求', async () => {
    const userStore = useUserStore()

    await expect(userStore.restoreUser()).resolves.toBe(false)
    expect(tokenState.refresh).not.toHaveBeenCalled()
    expect(userStore.isLoggedIn).toBe(false)
  })

  it('restores identity from a valid token when the username cache is missing', async () => {
    tokenState.token = 'valid-token'
    tokenState.payload = {
      username: 'token-user',
      email: 'token@example.com',
      permission_level: 'admin'
    }
    const userStore = useUserStore()

    await expect(userStore.restoreUser()).resolves.toBe(true)
    expect(userStore.isLoggedIn).toBe(true)
    expect(userStore.username).toBe('token-user')
    expect(userStore.email).toBe('token@example.com')
    expect(userStore.permissionLevel).toBe('admin')
    expect(localStorage.getItem('username')).toBe('token-user')
  })

  it('clears stale user state when refresh cannot recover the session', async () => {
    localStorage.setItem('username', 'tester')
    tokenState.refresh.mockResolvedValue(false)
    const userStore = useUserStore()

    await expect(userStore.restoreUser()).resolves.toBe(false)
    expect(userStore.isLoggedIn).toBe(false)
    expect(localStorage.getItem('username')).toBeNull()
  })
})
