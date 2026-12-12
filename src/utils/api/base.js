/**
 * API 基础客户端
 * 包含 token 管理和核心请求方法
 */
import { getCsrfToken, fetchCsrfToken } from '../csrf'
import { API_CONFIG } from './config'

const CSRF_SKIP_ENDPOINTS = [
  '/api/v1/csrf-token',
  '/api/v1/public-key',
  '/api/v1/register'
]

// 这些端点的 401 是业务结果（密码错误、refresh 失效等），
// 不能触发「刷新 token 后重试」的自动恢复流程。
const AUTH_401_SKIP_ENDPOINTS = [
  '/api/v1/login',
  '/api/v1/register',
  '/api/v1/refresh',
  '/api/v1/csrf-token',
  '/api/v1/logout'
]

const MAX_REFRESH_RETRIES = 2
const RATE_LIMIT_EVENT = 'api-rate-limited'

function notifyRateLimited(response, url, enabled = true) {
  if (!enabled || response?.status !== 429 || typeof window === 'undefined') return

  const retryAfterValue = Number.parseInt(response.headers?.get?.('Retry-After'), 10)
  const retryAfter = Number.isFinite(retryAfterValue) && retryAfterValue > 0 ? retryAfterValue : null
  window.dispatchEvent(new CustomEvent(RATE_LIMIT_EVENT, {
    detail: { retryAfter, url }
  }))
}

export function normalizeApiError(error, fallbackMessage = '请求失败') {
  if (error?.name === 'AbortError' || error?.code === 'REQUEST_ABORTED') {
    const normalized = new Error('请求已取消', { cause: error })
    normalized.name = 'ApiError'
    normalized.code = 'REQUEST_ABORTED'
    normalized.isCanceled = true
    return normalized
  }

  const normalized = new Error(error?.message || fallbackMessage, { cause: error })
  normalized.name = 'ApiError'
  normalized.code = error?.code || 'API_REQUEST_FAILED'
  normalized.status = error?.status
  return normalized
}

function needsCsrfToken(url) {
  return !CSRF_SKIP_ENDPOINTS.some(endpoint => url.includes(endpoint))
}

function canRecoverFrom401(url) {
  return !AUTH_401_SKIP_ENDPOINTS.some(endpoint => url.includes(endpoint))
}

export const apiUrl = import.meta.env.VITE_API_BASE || '/api/v1'

export function getValidToken() {
  // 1. 优先从 window.userStore 获取
  if (window.userStore && typeof window.userStore.getAccessToken === 'function') {
    try {
      const token = window.userStore.getAccessToken()
      if (token && token.trim()) {
        console.debug('[Token] Found token in window.userStore')
        return token
      }
    } catch (_e) { /* window.userStore not available */ }
  }
  
  // 2. 尝试从 window.api 关联的 userStore 获取
  if (window.api && window.api._userStore && typeof window.api._userStore.getAccessToken === 'function') {
    try {
      const token = window.api._userStore.getAccessToken()
      if (token && token.trim()) {
        console.debug('[Token] Found token in window.api._userStore')
        return token
      }
    } catch (_e) { /* window.api._userStore not available */ }
  }
  
  // 3. Fallback: sessionStorage (tokenManager 备份)
  const sessionToken = sessionStorage.getItem('_token')
  if (sessionToken && sessionToken.trim()) {
    console.debug('[Token] Found token in sessionStorage')
    return sessionToken
  }
  
  // 4. Fallback: localStorage
  const localToken = localStorage.getItem('access_token')
  if (localToken && localToken.trim()) {
    console.debug('[Token] Found token in localStorage')
    return localToken
  }
  
  console.warn('[Token] No valid token found in any storage, window.userStore exists:', !!window.userStore)
  return null
}

/**
 * 统一处理会话失效：清理当前账户并广播一次全局提示。
 * 宿主页面监听 `session-expired` 事件展示「会话已过期」。
 */
export function handleSessionExpired(store = null) {
  const effectiveStore = store || (typeof window !== 'undefined' ? window.userStore : null)
  if (effectiveStore && typeof effectiveStore.clearUser === 'function') {
    effectiveStore.clearUser()
  }
  if (typeof window !== 'undefined' && typeof window.dispatchEvent === 'function') {
    window.dispatchEvent(new CustomEvent('session-expired', {
      detail: { message: '会话已过期，请重新登录' }
    }))
  }
}

export function createBaseClient(userStore = null) {
  if (userStore) {
    window.userStore = userStore
  }

  const clientState = {
    refreshRetryCount: 0
  }

  const client = {
    state: clientState,

    createAbortController() {
      return new AbortController()
    },

    async request(url, options = {}, isRetry = false) {
      const { notifyRateLimit = true, ...requestOptions } = options
      let token = getValidToken()
      const isRefreshRequest = url.endsWith('/refresh') || url.includes('/refresh')
      const effectiveUserStore = userStore || window.userStore || null

      // Token 过期前自动刷新
      if (token && !isRefreshRequest) {
        try {
          const payload = JSON.parse(atob(token.split('.')[1]))
          const exp = payload.exp
          const now = Math.floor(Date.now() / 1000)

          if (now > exp) {
            console.debug('[API] Token expired, attempting refresh...')
            if (effectiveUserStore && effectiveUserStore.refreshAccessToken) {
              const success = await effectiveUserStore.refreshAccessToken()
              if (success) {
                token = getValidToken()
                console.debug('[API] Token refresh succeeded')
              } else {
                client.state.refreshRetryCount = 0
                console.warn('[API] Token refresh failed, clearing user')
                handleSessionExpired(effectiveUserStore)
                throw new Error('Token refresh failed')
              }
            }
          }
        } catch (e) {
          if (e.message !== 'Token refresh failed') {
            console.warn('[API] Invalid token format, setting to null')
            token = null
          } else {
            throw e
          }
        }
      }

      if (!token && !isRefreshRequest) {
        console.warn(`[API] No valid token found for request: ${url}`)
      }

      const fullUrl = url.startsWith('http') || url.startsWith('/api/') ? url : `${apiUrl}${url}`

      const isFormData = typeof FormData !== 'undefined' && requestOptions.body instanceof FormData
      const headers = { ...(requestOptions.headers || {}) }

      if (!isFormData && !headers['Content-Type']) {
        headers['Content-Type'] = 'application/json'
      }

      if (token) {
        headers['Authorization'] = `Bearer ${token}`
      }

      if (needsCsrfToken(fullUrl)) {
        const csrfToken = getCsrfToken()
        if (csrfToken) {
          headers['X-CSRF-Token'] = csrfToken
        }
      }

      const fetchOptions = {
        ...requestOptions,
        headers,
        credentials: 'include'
      }

      let response
      try {
        response = await fetch(fullUrl, fetchOptions)
      } catch (error) {
        if (error?.name === 'AbortError') throw normalizeApiError(error)
        throw normalizeApiError(error, '网络请求失败')
      }

      notifyRateLimited(response, fullUrl, notifyRateLimit)

      // 401 时即使当前没有内存 token（例如页面刚重载、refresh 尚未完成），
      // 只要本地存在登录用户，也要尝试用 refresh cookie 换一次 token 再重试；
      // 否则冷启动阶段的首个业务请求会永久失败，页面只能展示空的本地缓存。
      const hasStoredSession = Boolean(token) || Boolean(localStorage.getItem('username'))
      if (
        (response.status === 401 || response.status === 4001) &&
        !isRetry &&
        hasStoredSession &&
        canRecoverFrom401(fullUrl)
      ) {
        client.state.refreshRetryCount++

        if (client.state.refreshRetryCount >= MAX_REFRESH_RETRIES) {
          client.state.refreshRetryCount = 0
          handleSessionExpired(effectiveUserStore)
          throw new Error('Authentication failed')
        }

        try {
          if (effectiveUserStore && effectiveUserStore.refreshAccessToken) {
            const success = await effectiveUserStore.refreshAccessToken()
            if (success) {
              client.state.refreshRetryCount = 0
              return this.request(url, options, true)
            }
          }
          client.state.refreshRetryCount = 0
        } catch (refreshError) {
          client.state.refreshRetryCount = 0
          handleSessionExpired(effectiveUserStore)
          throw new Error('Authentication failed', { cause: refreshError })
        }
      }

      return response
    },

    async post(url, data) {
      const response = await this.request(url, {
        method: 'POST',
        body: JSON.stringify(data)
      })
      return response
    },

    async stream(url, data, signal = null) {
      let token = getValidToken()
      const fullUrl = url.startsWith('http') ? url : `${apiUrl}${url}`
      const effectiveUserStore = userStore || window.userStore || null

      const headers = {
        'Content-Type': 'application/json'
      }

      if (token) {
        headers['Authorization'] = `Bearer ${token}`
      }

      // 添加 CSRF token（如果需要）
      if (needsCsrfToken(fullUrl)) {
        const csrfToken = getCsrfToken()
        if (csrfToken) {
          headers['X-CSRF-Token'] = csrfToken
        }
      }

      const fetchOptions = {
        method: 'POST',
        headers,
        body: JSON.stringify(data),
        credentials: 'include'
      }

      if (signal) {
        fetchOptions.signal = signal
      }

      let response = await fetch(fullUrl, fetchOptions)

      if ((response.status === 401 || response.status === 4001) && token) {
        if (client.state.refreshRetryCount >= MAX_REFRESH_RETRIES) {
          client.state.refreshRetryCount = 0
          handleSessionExpired(effectiveUserStore)
          throw new Error('Token refresh retry limit exceeded')
        }

        client.state.refreshRetryCount++

        try {
          if (effectiveUserStore && effectiveUserStore.refreshAccessToken) {
            const success = await effectiveUserStore.refreshAccessToken()
            if (success) {
              token = getValidToken()
              headers['Authorization'] = `Bearer ${token}`
              client.state.refreshRetryCount = 0
              response = await fetch(fullUrl, fetchOptions)
            }
          }
        } catch (refreshError) {
          throw new Error('Stream token refresh failed', { cause: refreshError })
        }
      }

      return response
    },

    async get(url, params = {}) {
      const safeParams = params || {}
      const queryString = Object.keys(safeParams)
        .map(key => `${encodeURIComponent(key)}=${encodeURIComponent(safeParams[key])}`)
        .join('&')
      const fullUrl = queryString ? `${url}?${queryString}` : url
      return this.request(fullUrl, { method: 'GET' })
    },

    async put(url, data) {
      const response = await this.request(url, {
        method: 'PUT',
        body: JSON.stringify(data)
      })
      return response
    },

    async patch(url, data) {
      return this.request(url, {
        method: 'PATCH',
        body: JSON.stringify(data)
      })
    },

    async delete(url, data = null) {
      const options = { method: 'DELETE' }
      if (data) {
        options.body = JSON.stringify(data)
      }
      return this.request(url, options)
    }
  }

  return client
}

export default { createBaseClient }
