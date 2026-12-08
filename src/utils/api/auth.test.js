import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const { encryptLoginData, getCsrfToken, fetchCsrfToken } = vi.hoisted(() => ({
  encryptLoginData: vi.fn(),
  getCsrfToken: vi.fn(),
  fetchCsrfToken: vi.fn()
}))

vi.mock('../encryption', () => ({ encryptLoginData }))
vi.mock('../csrf', () => ({ getCsrfToken, fetchCsrfToken }))
vi.mock('./base', () => ({
  apiUrl: '/api/v1',
  getValidToken: vi.fn()
}))

import { createAuthClient } from './auth'

describe('auth API login errors', () => {
  beforeEach(() => {
    encryptLoginData.mockReset().mockResolvedValue(null)
    getCsrfToken.mockReset().mockReturnValue('csrf-token')
    fetchCsrfToken.mockReset()
  })

  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it('turns a 429 response into a clear rate-limit message', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce({ ok: true })
      .mockResolvedValueOnce({
        ok: false,
        status: 429,
        headers: { get: () => '30' },
        json: async () => ({ detail: 'Too Many Requests' })
      })
    vi.stubGlobal('fetch', fetchMock)

    const authApi = createAuthClient({})

    await expect(
      authApi.login({ email: 'user@example.com', password: 'secret123' })
    ).rejects.toThrow('登录请求过于频繁，请在 30 秒后重试')
  })

  it('keeps the backend detail for other login failures', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce({ ok: true })
      .mockResolvedValueOnce({
        ok: false,
        status: 401,
        headers: { get: () => null },
        json: async () => ({ detail: '邮箱或密码错误' })
      })
    vi.stubGlobal('fetch', fetchMock)

    const authApi = createAuthClient({})

    await expect(
      authApi.login({ email: 'user@example.com', password: 'wrong' })
    ).rejects.toThrow('邮箱或密码错误')
  })
})
