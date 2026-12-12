import { afterEach, describe, expect, it, vi } from 'vitest'

import { createFileClient } from './file'

const makeFile = () => new File(['content'], 'qa.txt', { type: 'text/plain' })

afterEach(() => {
  vi.useRealTimers()
  vi.restoreAllMocks()
  localStorage.removeItem('access_token')
  document.cookie = 'csrf_token=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/'
})

describe('file upload client', () => {
  it('surfaces backend message details for rejected uploads', async () => {
    const client = {
      request: vi.fn().mockResolvedValue({
        ok: false,
        status: 413,
        json: vi.fn().mockResolvedValue({ message: '文件大小超过限制 (10MB)' })
      })
    }

    await expect(createFileClient(client).uploadFile(makeFile())).rejects.toMatchObject({
      message: '文件大小超过限制 (10MB)',
      status: 413
    })
  })

  it('falls back to the HTTP status when the error body is not JSON', async () => {
    const client = {
      request: vi.fn().mockResolvedValue({
        ok: false,
        status: 400,
        json: vi.fn().mockRejectedValue(new SyntaxError('Unexpected token'))
      })
    }

    await expect(createFileClient(client).uploadFile(makeFile())).rejects.toMatchObject({
      message: 'Upload failed (HTTP 400)',
      status: 400
    })
  })

  it('aborts an upload that exceeds the client timeout', async () => {
    vi.useFakeTimers()
    const client = {
      request: vi.fn().mockImplementation((url, options) => new Promise((resolve, reject) => {
        options.signal.addEventListener('abort', () => {
          reject(new DOMException('Aborted', 'AbortError'))
        })
      }))
    }

    const request = createFileClient(client).uploadFile(makeFile(), null, { timeoutMs: 50 })
    const assertion = expect(request).rejects.toThrow('上传超时，请检查网络后重试')
    await vi.advanceTimersByTimeAsync(50)
    await assertion
  })

  it('uses XHR progress reporting without bypassing auth headers', async () => {
    localStorage.setItem('access_token', 'test-token')
    document.cookie = 'csrf_token=test-csrf'
    const onProgress = vi.fn()

    class FakeXHR {
      constructor() {
        this.upload = {}
        this.headers = {}
        FakeXHR.instance = this
      }
      open(method, url) {
        this.method = method
        this.url = url
      }
      setRequestHeader(name, value) {
        this.headers[name] = value
      }
      send() {
        this.upload.onprogress?.({ lengthComputable: true, loaded: 50, total: 100 })
        this.status = 200
        this.responseText = JSON.stringify({ id: 5, file_path: '/tmp/a.txt' })
        this.onload?.()
      }
    }
    vi.stubGlobal('XMLHttpRequest', FakeXHR)

    const client = { request: vi.fn() }
    const result = await createFileClient(client).uploadFile(makeFile(), null, { onProgress })

    expect(result.id).toBe(5)
    expect(client.request).not.toHaveBeenCalled()
    expect(FakeXHR.instance.headers.Authorization).toBe('Bearer test-token')
    expect(FakeXHR.instance.headers['X-CSRF-Token']).toBe('test-csrf')
    expect(onProgress).toHaveBeenCalledWith({ loaded: 50, total: 100, percent: 50 })
  })
})
