import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { createVisionClient } from './vision'

function createClientMock() {
  return { request: vi.fn() }
}

const pngFile = () => new File(['fixture'], 'layout.png', { type: 'image/png' })

describe('createVisionClient', () => {
  beforeEach(() => {
    vi.useRealTimers()
  })

  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it('posts the image as multipart and merges optional fields', async () => {
    const client = createClientMock()
    client.request.mockResolvedValue({
      ok: true,
      status: 200,
      json: async () => ({ description: '布局描述' })
    })
    const vision = createVisionClient(client)

    const result = await vision.analyzeImage(pngFile(), '描述布局', 'vision-model')

    expect(result).toEqual({ description: '布局描述' })
    const [url, options] = client.request.mock.calls[0]
    expect(url).toBe('/vision/analyze')
    expect(options.method).toBe('POST')
    expect(options.body).toBeInstanceOf(FormData)
    expect(options.body.get('prompt')).toBe('描述布局')
    expect(options.body.get('model')).toBe('vision-model')
  })

  it('forwards the user api key token when provided', async () => {
    const client = createClientMock()
    client.request.mockResolvedValue({
      ok: true,
      status: 200,
      json: async () => ({ text: '识别文字' })
    })
    const vision = createVisionClient(client)

    await vision.recognizeImageText(pngFile(), 'user-token')

    const [, options] = client.request.mock.calls[0]
    expect(options.body.get('api_key_token')).toBe('user-token')
  })

  it('surfaces the backend detail when the vision service rejects the image', async () => {
    const client = createClientMock()
    client.request.mockResolvedValue({
      ok: false,
      status: 503,
      clone() {
        return { json: async () => ({ detail: '所有视觉模型均失败' }) }
      }
    })
    const vision = createVisionClient(client)

    await expect(vision.recognizeImageText(pngFile())).rejects.toThrow('所有视觉模型均失败')
  })

  it('turns a stalled request into a readable timeout error', async () => {
    vi.useFakeTimers()
    const client = createClientMock()
    client.request.mockImplementation((_url, options) => new Promise((_resolve, reject) => {
      options.signal.addEventListener('abort', () => {
        const error = new Error('aborted')
        error.name = 'AbortError'
        reject(error)
      })
    }))
    const vision = createVisionClient(client)

    const pending = vision.analyzeImage(pngFile())
    const assertion = expect(pending).rejects.toThrow('图片处理超时')
    await vi.advanceTimersByTimeAsync(90000)
    await assertion
  })
})
