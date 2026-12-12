/**
 * API AiCloud 沙箱环境模块
 * 后端端点: /api/v1/aicloud
 */
export function createAiCloudClient(client) {
  return {
    // ========== 聊天 ==========
    async chat(message, params = {}, api_key_token = null) {
      const response = await client.post('/aicloud/chat', {
        message,
        api_key_token,
        ...params
      })
      if (response.ok) {
        return await response.json()
      }
      throw new Error('AiCloud 聊天失败')
    },

    async chatStream(message, signal, params = {}, api_key_token = null) {
      const response = await client.stream('/aicloud/chat/stream', {
        message,
        api_key_token,
        ...params
      }, signal)
      if (response.ok) {
        return response
      }
      throw new Error('AiCloud 流式聊天失败')
    },

    // ========== 沙箱文件操作 ==========
    async readFile(path) {
      const response = await client.post('/aicloud/read', { path })
      if (response.ok) {
        return await response.json()
      }
      throw new Error('读取沙箱文件失败')
    },

    async writeFile(path, content) {
      const response = await client.post('/aicloud/write', { path, content })
      if (response.ok) {
        return await response.json()
      }
      throw new Error('写入沙箱文件失败')
    },

    async executeCode(code, language = 'python', timeout = 10) {
      const response = await client.post('/aicloud/execute', {
        code,
        language,
        timeout
      })
      if (response.ok) {
        return await response.json()
      }
      throw new Error('沙箱代码执行失败')
    },

    // ========== 历史消息 ==========
    async getHistory(limit = 50, offset = 0) {
      const response = await client.get('/aicloud/history', { limit, offset })
      if (!response.ok) {
        const payload = await response.json().catch(() => ({}))
        throw new Error(payload.detail || payload.message || '加载历史记录失败')
      }
      const data = await response.json()
      return Array.isArray(data) ? data : []
    },

    async searchHistory(keyword) {
      try {
        // 后端 GET /aicloud/history/search 使用 keyword 参数（FRESCAN-51）。
        const response = await client.get('/aicloud/history/search', { keyword })
        if (response.ok) {
          return await response.json()
        }
        return []
      } catch (error) {
        return []
      }
    },

    async exportHistory(sessionId) {
      try {
        const response = await client.get(`/aicloud/history/export/${sessionId}`)
        if (response.ok) {
          return await response.json()
        }
        return null
      } catch (error) {
        return null
      }
    },

    async deleteHistory(sessionId) {
      try {
        const response = await client.delete(`/aicloud/history/${sessionId}`)
        if (response.ok) {
          return await response.json()
        }
        return { success: false }
      } catch (error) {
        return { success: false }
      }
    },

    // ========== 审查列表 ==========
    async getAuditLogs(params = {}) {
      try {
        const response = await client.get('/aicloud/audit-logs', params)
        if (response.ok) {
          return await response.json()
        }
        return { logs: [] }
      } catch (error) {
        return { logs: [] }
      }
    },

    async getReviews() {
      try {
        const response = await client.get('/aicloud/reviews')
        if (response.ok) {
          return await response.json()
        }
        return { reviews: [] }
      } catch (error) {
        return { reviews: [] }
      }
    },

    async approveReview(reviewId) {
      try {
        const response = await client.post('/aicloud/reviews/approve', {
          review_id: reviewId
        })
        if (response.ok) {
          return await response.json()
        }
        return { success: false }
      } catch (error) {
        return { success: false }
      }
    },

    async rejectReview(reviewId) {
      try {
        const response = await client.post('/aicloud/reviews/reject', {
          review_id: reviewId
        })
        if (response.ok) {
          return await response.json()
        }
        return { success: false }
      } catch (error) {
        return { success: false }
      }
    },

    // ========== 模型列表 ==========
    async getModels() {
      try {
        const response = await client.get('/aicloud/models')
        if (response.ok) {
          return await response.json()
        }
        return { models: [] }
      } catch (error) {
        return { models: [] }
      }
    },

    // ========== 知识库 ==========
    async uploadKnowledge(file, metadata = {}) {
      const formData = new FormData()
      formData.append('file', file)
      Object.keys(metadata).forEach(key => {
        formData.append(key, metadata[key])
      })

      const response = await client.request('/aicloud/knowledge/upload', {
        method: 'POST',
        body: formData
      })
      if (response.ok) {
        return await response.json()
      }
      let detail
      try {
        const payload = await response.clone().json()
        detail = payload?.detail || payload?.message || null
      } catch {
        detail = null
      }
      throw new Error(detail || `上传知识库文档失败 (${response.status})`)
    },

    async listKnowledgeDocs() {
      try {
        const response = await client.get('/aicloud/knowledge/docs')
        if (response.ok) {
          return await response.json()
        }
        return { docs: [] }
      } catch (error) {
        return { docs: [] }
      }
    },

    async deleteKnowledgeDoc(docId) {
      try {
        const response = await client.delete(`/aicloud/knowledge/docs/${docId}`)
        if (response.ok) {
          return await response.json()
        }
        return { success: false }
      } catch (error) {
        return { success: false }
      }
    },

    async retryKnowledgeDoc(docId) {
      const response = await client.post(`/aicloud/knowledge/docs/${docId}/retry`)
      if (response.ok) {
        return await response.json()
      }
      let detail
      try {
        const payload = await response.clone().json()
        detail = payload?.detail || payload?.message || null
      } catch {
        detail = null
      }
      throw new Error(detail || `重试文档处理失败 (${response.status})`)
    },

    async searchKnowledge(query, { timeoutMs = 25000 } = {}) {
      const controller = new AbortController()
      let timedOut = false
      const timer = setTimeout(() => {
        timedOut = true
        controller.abort()
      }, timeoutMs)
      try {
        const response = await client.post(
          '/aicloud/knowledge/search',
          { query },
          { signal: controller.signal }
        )
        if (response.ok) {
          return await response.json()
        }
        let detail
        try {
          const payload = await response.clone().json()
          detail = payload?.detail || payload?.message || null
        } catch {
          detail = null
        }
        throw new Error(detail || `知识库检索失败 (${response.status})`)
      } catch (error) {
        if (timedOut) {
          throw new Error('知识库检索超时，请稍后重试', { cause: error })
        }
        throw error
      } finally {
        clearTimeout(timer)
      }
    }
  }
}

export default { createAiCloudClient }
