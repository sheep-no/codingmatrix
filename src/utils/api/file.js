/**
 * API 文件管理模块 (v5.0.2 端点修复)
 * 后端端点:
 * - POST /api/v1/files/upload
 * - GET /api/v1/files/{file_id}/download
 * - POST /api/v1/files/upload/init
 * - POST /api/v1/files/upload/chunk/{file_id}/{chunk_index}
 * - POST /api/v1/files/upload/merge/{file_id}
 */
import { apiUrl, getValidToken } from './base'
import { getCsrfToken } from '../csrf'

function canceledUploadError() {
  const error = new Error('上传已取消')
  error.name = 'AbortError'
  error.isCanceled = true
  return error
}

function uploadWithProgress(url, formData, { timeoutMs, onProgress, signal }) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(canceledUploadError())
      return
    }

    const xhr = new XMLHttpRequest()
    let settled = false
    let timedOut = false

    const cleanup = () => {
      signal?.removeEventListener?.('abort', handleSignalAbort)
    }
    const finish = (callback, value) => {
      if (settled) return
      settled = true
      cleanup()
      callback(value)
    }
    const handleSignalAbort = () => xhr.abort()

    signal?.addEventListener?.('abort', handleSignalAbort, { once: true })
    xhr.open('POST', url)
    xhr.withCredentials = true
    xhr.timeout = timeoutMs

    const token = getValidToken()
    if (token) xhr.setRequestHeader('Authorization', `Bearer ${token}`)
    const csrfToken = getCsrfToken()
    if (csrfToken) xhr.setRequestHeader('X-CSRF-Token', csrfToken)

    if (typeof onProgress === 'function') {
      xhr.upload.onprogress = (event) => {
        if (!event.lengthComputable || !event.total) return
        onProgress({
          loaded: event.loaded,
          total: event.total,
          percent: Math.round((event.loaded / event.total) * 100)
        })
      }
    }

    xhr.onload = () => {
      if (xhr.status >= 200 && xhr.status < 300) {
        try {
          finish(resolve, JSON.parse(xhr.responseText))
        } catch {
          finish(reject, new Error('上传响应解析失败'))
        }
        return
      }
      let message = `Upload failed (HTTP ${xhr.status})`
      try {
        const body = JSON.parse(xhr.responseText)
        message = body?.detail || body?.message || body?.error || message
      } catch {
        // 非 JSON 错误响应沿用状态码文案
      }
      const error = new Error(message)
      error.status = xhr.status
      finish(reject, error)
    }
    xhr.onerror = () => finish(reject, new Error('网络请求失败'))
    xhr.ontimeout = () => {
      timedOut = true
      finish(reject, new Error('上传超时，请检查网络后重试'))
    }
    xhr.onabort = () => {
      if (!timedOut) finish(reject, canceledUploadError())
    }

    xhr.send(formData)
  })
}

export function createFileClient(client) {
  const DEFAULT_UPLOAD_TIMEOUT_MS = 120 * 1000

  async function readUploadError(response) {
    try {
      const body = await response.json()
      return body?.detail || body?.message || body?.error || `Upload failed (HTTP ${response.status})`
    } catch {
      return `Upload failed (HTTP ${response.status})`
    }
  }

  return {
    async uploadFile(file, conversationId = null, options = {}) {
      const formData = new FormData()
      formData.append('file', file)
      if (conversationId) {
        formData.append('conversation_id', conversationId)
      }

      const controller = typeof AbortController !== 'undefined' ? new AbortController() : null
      const timeoutMs = Number(options.timeoutMs) > 0
        ? Number(options.timeoutMs)
        : DEFAULT_UPLOAD_TIMEOUT_MS

      if (typeof options.onProgress === 'function' && typeof XMLHttpRequest !== 'undefined') {
        const uploadUrl = apiUrl.endsWith('/') ? `${apiUrl}files/upload` : `${apiUrl}/files/upload`
        try {
          return await uploadWithProgress(uploadUrl, formData, {
            timeoutMs,
            onProgress: options.onProgress,
            signal: options.signal
          })
        } catch (error) {
          // 401 交给基础客户端刷新令牌后重试一次，避免带进度上传绕过自动续期。
          if (error?.status !== 401) throw error
        }
      }

      const timeoutId = controller ? setTimeout(() => controller.abort(), timeoutMs) : null
      let abortedByUser = false
      const handleExternalAbort = () => {
        abortedByUser = true
        controller?.abort()
      }
      if (options.signal?.aborted) handleExternalAbort()
      else options.signal?.addEventListener?.('abort', handleExternalAbort, { once: true })

      try {
        const response = await client.request('/files/upload', {
          method: 'POST',
          body: formData,
          signal: controller?.signal
        })

        if (response.ok) {
          return await response.json()
        }

        const error = new Error(await readUploadError(response))
        error.status = response.status
        throw error
      } catch (error) {
        if (error?.name === 'AbortError' || error?.code === 'REQUEST_ABORTED') {
          if (abortedByUser) throw canceledUploadError()
          throw new Error('上传超时，请检查网络后重试', { cause: error })
        }
        throw error
      } finally {
        if (timeoutId) clearTimeout(timeoutId)
        options.signal?.removeEventListener?.('abort', handleExternalAbort)
      }
    },

    async initMultipartUpload(filename, fileSize, conversationId = null) {
      const response = await client.post('/files/upload/init', {
        filename,
        file_size: fileSize,
        conversation_id: conversationId
      })
      if (response.ok) {
        return await response.json()
      } else {
        throw new Error(await readUploadError(response))
      }
    },

    async uploadChunk(fileId, chunkIndex, chunk) {
      const formData = new FormData()
      formData.append('file_id', fileId)
      formData.append('chunk_index', chunkIndex)
      formData.append('chunk', chunk)

      const response = await client.request(`/files/upload/chunk/${fileId}/${chunkIndex}`, {
        method: 'POST',
        body: formData
      })

      if (response.ok) {
        return await response.json()
      } else {
        const error = await response.json()
        throw new Error(error.detail || 'Chunk upload failed')
      }
    },

    async mergeChunks(fileId) {
      const response = await client.post(`/files/upload/merge/${fileId}`)
      if (response.ok) {
        return await response.json()
      } else {
        const error = await response.json()
        throw new Error(error.detail || 'Merge chunks failed')
      }
    },

    async downloadFile(fileId, filename) {
      try {
        const response = await client.get(`/files/${fileId}/download`)
        if (response.ok) {
          const blob = await response.blob()
          const url = window.URL.createObjectURL(blob)
          const a = document.createElement('a')
          a.href = url
          a.download = filename || `file_${fileId}`
          document.body.appendChild(a)
          a.click()
          document.body.removeChild(a)
          window.URL.revokeObjectURL(url)
          return true
        }
        return false
      } catch (error) {
        return false
      }
    }
  }
}

export default { createFileClient }
