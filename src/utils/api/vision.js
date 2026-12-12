// 后端整链预算 60s、接口层兜底 75s，前端略宽留出网络与解析余量。
const VISION_TIMEOUT_MS = 90000

async function readErrorMessage(response) {
  try {
    const payload = await response.clone().json()
    return payload?.detail || payload?.message || null
  } catch {
    return null
  }
}

export function createVisionClient(client) {
  async function uploadRequest(path, file, fields = {}, apiKeyToken) {
    const formData = new FormData()
    formData.append('file', file)
    Object.entries(fields).forEach(([key, value]) => {
      if (value !== undefined && value !== null) formData.append(key, value)
    })
    if (apiKeyToken) formData.append('api_key_token', apiKeyToken)

    const controller = new AbortController()
    const timer = setTimeout(() => controller.abort(), VISION_TIMEOUT_MS)

    let response
    try {
      response = await client.request(`/vision/${path}`, {
        method: 'POST',
        body: formData,
        signal: controller.signal
      })
    } catch (error) {
      if (error?.name === 'AbortError' || error?.code === 'REQUEST_ABORTED') {
        throw new Error('图片处理超时，请稍后重试或更换图片。', { cause: error })
      }
      throw error
    } finally {
      clearTimeout(timer)
    }

    if (!response.ok) {
      const detail = await readErrorMessage(response)
      throw new Error(detail || `视觉服务请求失败 (${response.status})`)
    }
    return response.json()
  }

  return {
    analyzeImage(file, prompt, model, apiKeyToken) {
      return uploadRequest('analyze', file, { prompt, model }, apiKeyToken)
    },
    recognizeImageText(file, apiKeyToken) {
      return uploadRequest('ocr', file, {}, apiKeyToken)
    },
    generateCodeFromImage(file, requirement, apiKeyToken) {
      return uploadRequest('code-from-image', file, { requirement }, apiKeyToken)
    },
    checkImageSafety(file, apiKeyToken) {
      return uploadRequest('check-safety', file, {}, apiKeyToken)
    }
  }
}

export default { createVisionClient }
