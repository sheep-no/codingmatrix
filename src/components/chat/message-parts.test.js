import { mount } from '@vue/test-utils'
import { describe, expect, it, vi } from 'vitest'

import MessageAttachments from './MessageAttachments.vue'
import MessageList from './MessageList.vue'
import MessageThinking from './MessageThinking.vue'
import FilePreview from '../FilePreview.vue'

describe('message parts', () => {
  it('renders image attachments with accessible lazy-loaded images', () => {
    const wrapper = mount(MessageAttachments, {
      props: { files: [{ name: 'preview.png', preview: '/preview.png' }] }
    })

    const image = wrapper.get('img')
    expect(image.attributes()).toMatchObject({
      src: '/preview.png',
      alt: 'preview.png',
      loading: 'lazy',
      decoding: 'async',
      width: '200',
      height: '150'
    })
    expect(wrapper.text()).toContain('preview.png')
  })

  it('loads a thumbnail first and exposes the original image on demand', () => {
    const wrapper = mount(MessageAttachments, {
      props: {
        files: [{ name: 'large.png', thumbnail: 'data:image/webp;base64,thumb', originalUrl: '/original.png' }]
      }
    })

    expect(wrapper.get('img').attributes('src')).toBe('data:image/webp;base64,thumb')
    expect(wrapper.get('a').attributes('href')).toBe('/original.png')
  })

  it('shows a stable fallback when an attachment URL is missing', () => {
    const wrapper = mount(MessageAttachments, { props: { files: [{ name: 'missing.png' }] } })

    expect(wrapper.find('img').exists()).toBe(false)
    expect(wrapper.text()).toContain('图片预览不可用')
  })

  it('renders non-image attachments as a document entry with its download link', () => {
    const wrapper = mount(MessageAttachments, {
      props: {
        files: [{
          id: 6,
          name: 'upload-test.txt',
          category: 'document',
          originalUrl: '/api/v1/files/6/download'
        }]
      }
    })

    const doc = wrapper.get('.attachment-document')
    expect(doc.text()).toContain('upload-test.txt')
    expect(doc.attributes('href')).toBe('/api/v1/files/6/download')
    expect(wrapper.find('img').exists()).toBe(false)
  })

  it('defers an original-only image until the user opens its link', () => {
    const wrapper = mount(MessageAttachments, {
      props: { files: [{ name: 'original.png', originalUrl: '/original.png' }] }
    })

    expect(wrapper.find('img').exists()).toBe(false)
    expect(wrapper.get('a').attributes('href')).toBe('/original.png')
    expect(wrapper.text()).toContain('图片预览不可用')
  })

  it('reuses the prepared thumbnail in the composer preview', () => {
    const objectUrlSpy = vi.spyOn(URL, 'createObjectURL')
    const wrapper = mount(FilePreview, {
      props: {
        file: {
          name: 'prepared.png',
          type: 'image/png',
          size: 100,
          thumbnail: 'data:image/webp;base64,prepared'
        }
      }
    })

    expect(wrapper.get('img').attributes()).toMatchObject({
      src: 'data:image/webp;base64,prepared',
      decoding: 'async',
      width: '40',
      height: '40'
    })
    expect(objectUrlSpy).not.toHaveBeenCalled()
    objectUrlSpy.mockRestore()
  })

  it('shows upload percentage, elapsed time and a cancel action', () => {
    const wrapper = mount(FilePreview, {
      props: {
        file: {
          name: 'large.zip',
          type: 'application/zip',
          size: 12 * 1024 * 1024,
          uploading: true,
          uploadProgress: 42,
          uploadElapsedSeconds: 7
        }
      }
    })

    expect(wrapper.text()).toContain('上传中 42% · 7 秒')
    const progress = wrapper.get('[role="progressbar"]')
    expect(progress.attributes('aria-valuenow')).toBe('42')
    expect(wrapper.get('.upload-progress-fill').attributes('style')).toContain('width: 42%')
    expect(wrapper.get('.remove-btn').attributes('title')).toBe('取消上传')
  })

  it('renders grouped thinking with the supplied markdown renderer', () => {
    const renderMarkdown = vi.fn(content => `<p>${content}</p>`)
    const wrapper = mount(MessageThinking, {
      props: {
        message: {
          reasoning: 'combined',
          thinkingGroups: { Planner: { model: 'model-a', content: 'plan' } },
          isStreaming: false
        },
        renderMarkdown
      }
    })

    expect(wrapper.text()).toContain('Planner 思考过程')
    expect(wrapper.text()).toContain('(model-a)')
    expect(wrapper.html()).toContain('<p>plan</p>')
    expect(renderMarkdown).toHaveBeenCalledWith('plan')
  })

  it('keeps legacy reasoning content compatible', () => {
    const wrapper = mount(MessageThinking, {
      props: {
        message: { reasoning: 'legacy reasoning', isStreaming: true },
        renderMarkdown: content => `<p>${content}</p>`
      }
    })

    expect(wrapper.text()).toContain('正在思考...')
    expect(wrapper.html()).toContain('<p>legacy reasoning</p>')
  })

  it('collapses the thinking block once streaming ends', () => {
    const wrapper = mount(MessageThinking, {
      props: {
        message: { reasoning: 'done reasoning', isStreaming: false },
        renderMarkdown: content => `<p>${content}</p>`
      }
    })

    expect(wrapper.get('details').attributes('open')).toBeUndefined()
    expect(wrapper.text()).toContain('深度思考过程')
  })

  it('keeps the thinking block expanded while streaming', () => {
    const wrapper = mount(MessageThinking, {
      props: {
        message: { reasoning: 'streaming reasoning', isStreaming: true },
        renderMarkdown: content => `<p>${content}</p>`
      }
    })

    expect(wrapper.get('details').attributes('open')).toBeDefined()
  })

  it('renders message items with stable accessibility labels', () => {
    const wrapper = mount(MessageList, {
      props: {
        startIndex: 20,
        messages: [
          { id: 'user-message', prompt: 'hello' },
          { id: 'stream-message', isStreaming: true }
        ]
      },
      slots: {
        default: '<span class="slot-content">message</span>'
      }
    })

    const items = wrapper.findAll('article')
    expect(items).toHaveLength(2)
    expect(items[0].attributes('aria-label')).toBe('用户消息')
    expect(items[1].attributes('aria-label')).toBe('AI 正在回复中')
  })
})
