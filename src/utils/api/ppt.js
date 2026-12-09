/**
 * API PPT 生成模块
 *
 * 后端端点:
 * - POST /pptx/generate_task       - 异步任务生成
 * - GET  /pptx/download/{ppt_id}   - 下载
 * - GET  /pptx/preview/{ppt_id}    - HTML 预览
 * - GET  /pptx/{ppt_id}/slides     - 幻灯片数据
 * - DELETE /pptx/{task_id}/cancel  - 取消任务
 * - POST /pptx/{task_id}/update    - 增量更新
 * - POST /pptx/{task_id}/modify    - 视觉增强修改
 * - GET  /pptx/{task_id}/analyze   - 分析 PPT 状态
 * - GET  /pptx/templates           - 获取模板列表
 * - GET  /pptx/history             - 获取历史记录
 * - DELETE /pptx/history/{task_id} - 删除历史记录
 * - GET  /pptx/history/stats       - 获取统计信息
 * - WS   /ws/ppt/{task_id}         - WebSocket 进度推送
 */
import { consumeJsonStream } from '../streamParser'

export function createPptClient(client) {
  return {
    async createOutline(payload, { onEvent, signal } = {}) {
      // 大纲生成优先使用一次性 JSON 响应：部分模型的 SSE 会在首个增量后长时间阻塞，
      // 页面只能一直停在「正在生成大纲」，而同样的请求用 JSON 可以在数秒内完成。
      const response = await client.request('/pptx/outlines', {
        method: 'POST',
        body: JSON.stringify(payload),
        headers: { Accept: 'application/json' },
        signal,
      })
      if (!response.ok) {
        const error = await response.json().catch(() => ({}))
        throw new Error(error.detail || '创建大纲失败')
      }
      const contentType = response.headers.get('content-type') || ''
      if (contentType.includes('text/event-stream')) {
        let draft = null
        let streamError = ''
        await consumeJsonStream(response, event => {
          onEvent?.(event)
          if (event?.type === 'done' && event.draft) draft = event.draft
          if (event?.type === 'error') streamError = event.message || '大纲生成失败'
        }, { signal })
        if (streamError) throw new Error(streamError)
        if (!draft) throw new Error('大纲生成失败')
        return draft
      }
      return await response.json()
    },

    async updateOutline(outlineId, payload) {
      const response = await client.patch(`/pptx/outlines/${outlineId}`, payload)
      if (response.ok) return await response.json()
      const error = await response.json()
      throw new Error(error.detail || '更新大纲失败')
    },

    async getOutline(outlineId, version) {
      const suffix = version ? `?version=${version}` : ''
      const response = await client.get(`/pptx/outlines/${outlineId}${suffix}`)
      if (response.ok) return await response.json()
      throw new Error('加载对应版本的大纲失败')
    },

    async deleteOutline(outlineId) {
      const response = await client.delete(`/pptx/outlines/${outlineId}`)
      if (response.ok) return await response.json()
      const error = await response.json()
      throw new Error(error.detail || '删除大纲失败')
    },

    async approveOutline(outlineId) {
      const response = await client.post(`/pptx/outlines/${outlineId}/approve`)
      if (response.ok) return await response.json()
      const error = await response.json()
      throw new Error(error.detail || '批准大纲失败')
    },

    async generateFromOutline(outlineId, qualityMode = 'standard', outlineVersion = null, options = {}) {
      const response = await client.post(`/pptx/outlines/${outlineId}/generate`, {
        quality_mode: qualityMode,
        outline_version: outlineVersion,
        output_format: options.output_format || 'pptx',
        auto_images: options.auto_images !== false,
        enable_animation: options.enable_animation !== false,
        api_key_token: options.api_key_token || null,
      })
      if (response.ok) return await response.json()
      const error = await response.json()
      throw new Error(error.message || error.detail || '创建 PPT 任务失败')
    },

    async getQualityReport(taskId) {
      const response = await client.get(`/pptx/${taskId}/quality-report`)
      if (response.ok) return await response.json()
      return null
    },

    async getTemplatePreview(templateId, page = 1) {
      const response = await client.get(`/pptx/templates/${templateId}/preview/${page}`)
      if (response.ok) return response
      return null
    },

    async regenerateOutlineSlide(outlineId, slideId, qualityMode, slide, outlineVersion, options = {}) {
      const payload = {
        quality_mode: qualityMode,
        slide,
        outline_version: outlineVersion,
        output_format: options.output_format || 'pptx',
        auto_images: options.auto_images !== false,
        enable_animation: options.enable_animation !== false,
        api_key_token: options.api_key_token || null,
      }
      if (options.instruction) payload.instruction = options.instruction
      const response = await client.post(`/pptx/outlines/${outlineId}/slides/${slideId}/regenerate`, payload)
      if (response.ok) return await response.json()
      const error = await response.json()
      const failure = new Error(error.message || (typeof error.detail === 'string' ? error.detail : '页面修改失败'))
      if (error.details?.outline_version) failure.savedVersion = error.details.outline_version
      throw failure
    },

    async createPptTask(prompt, conversationId = null, api_key_token = null, options = {}) {
      const response = await client.post('/pptx/generate_task', {
        prompt,
        conversation_id: conversationId,
        api_key_token,
         template: options.template || options.template_id || 'auto',
         slide_count: options.slide_count || 10,
         options: {
           auto_images: options.auto_images !== false,
           enable_animation: options.enable_animation !== false,
         },
        output_format: options.output_format || 'pptx',
      })
      if (response.ok) {
        return await response.json()
      } else {
        const error = await response.json().catch(() => ({}))
        throw new Error(error.message || error.detail || '创建 PPT 任务失败')
      }
    },

    async getPPTSlides(pptId) {
      try {
        const response = await client.get(`/pptx/${pptId}/slides`)
        if (response.ok) {
          return await response.json()
        }
        return null
      } catch (e) {
        console.debug('[ppt] 获取幻灯片失败:', e.message)
        return null
      }
    },

    async previewPPTHtml(pptId) {
      try {
        const response = await client.get(`/pptx/preview/${pptId}`)
        if (response.ok) {
          return await response.text()
        }
        return null
      } catch {
        return null
      }
    },

    async downloadPPT(pptId, format = 'pptx') {
      try {
        if (format === 'pdf') return await this.downloadPDF(pptId)
        const response = await client.get(`/pptx/download/${pptId}?format=${format}`)
        if (response.ok) {
          return await response.blob()
        }
        throw new Error('Download failed')
      } catch (error) {
        throw new Error(error.message || 'Download failed', { cause: error })
      }
    },

    async downloadPDF(pptId) {
      const response = await client.get(`/pptx/download/${pptId}/pdf`)
      if (response.ok) return await response.blob()
      const error = await response.json().catch(() => ({}))
      const message = error.detail
        || error.message
        || (response.status === 501 ? '当前服务未安装 PDF 转换组件，请改用 PPTX 下载' : 'PDF 下载失败')
      const failure = new Error(message)
      failure.status = response.status
      throw failure
    },

    async cancelPptTask(taskId) {
      try {
        const response = await client.delete(`/pptx/${taskId}/cancel`)
        if (response.ok) {
          return await response.json()
        }
        return { success: false }
      } catch {
        return { success: false }
      }
    },

    async updatePpt(taskId, data) {
      try {
        const response = await client.post(`/pptx/${taskId}/update`, data)
        if (response.ok) {
          return await response.json()
        }
        throw new Error('Update failed')
      } catch (error) {
        throw new Error(error.message || 'Update failed', { cause: error })
      }
    },

    async modifyPpt(taskId, userInput, apiKeyToken = null, analyzeBeforeModify = true) {
      try {
        const response = await client.post(`/pptx/${taskId}/modify`, {
          user_input: userInput,
          api_key_token: apiKeyToken,
          analyze_before_modify: analyzeBeforeModify,
        })
        if (response.ok) {
          return await response.json()
        }
        const error = await response.json()
        throw new Error(error.message || error.detail || 'Modify failed')
      } catch (error) {
        throw new Error(error.message || 'Modify failed', { cause: error })
      }
    },

    async analyzePpt(taskId, slideNumber = null, { startSlide = null, maxSlides = null } = {}) {
      try {
        const params = new URLSearchParams()
        if (slideNumber) params.set('slide_number', slideNumber)
        if (!slideNumber && startSlide) params.set('start_slide', startSlide)
        if (!slideNumber && maxSlides) params.set('max_slides', maxSlides)
        const query = params.toString()
        const url = `/pptx/${taskId}/analyze${query ? `?${query}` : ''}`
        const response = await client.get(url)
        if (response.ok) {
          return await response.json()
        }
        return null
      } catch {
        return null
      }
    },

    async getTemplates(category = null, { topic, scenario } = {}) {
      try {
        const params = new URLSearchParams()
        if (category) params.set('category', category)
        if (topic) params.set('topic', topic)
        if (scenario) params.set('scenario', scenario)
        const url = `/pptx/templates${params.size ? `?${params}` : ''}`
        const response = await client.get(url)
        if (response.ok) {
          return await response.json()
        }
        return { templates: [] }
      } catch {
        return { templates: [] }
      }
    },

    async getHistory(page = 1, pageSize = 20) {
      const response = await client.get(
        `/pptx/history?page=${page}&page_size=${pageSize}`
      )
      if (response.ok) {
        return await response.json()
      }
      const error = await response.json().catch(() => ({}))
      throw new Error(error.detail || '加载历史失败')
    },

    async deleteHistory(taskId) {
      const response = await client.delete(`/pptx/history/${taskId}`)
      if (response.ok) {
        return await response.json()
      }
      const error = await response.json().catch(() => ({}))
      throw new Error(error.detail || '删除历史失败')
    },

    async restoreHistory(trashId) {
      const response = await client.post(`/pptx/history/restore/${trashId}`)
      if (response.ok) {
        return await response.json()
      }
      const error = await response.json().catch(() => ({}))
      throw new Error(error.detail || '撤销删除失败')
    },

    async getStats() {
      try {
        const response = await client.get('/pptx/history/stats')
        if (response.ok) {
          return await response.json()
        }
        return { total: 0, completed: 0, failed: 0 }
      } catch {
        return { total: 0, completed: 0, failed: 0 }
      }
    }
  }
}

export default { createPptClient }
