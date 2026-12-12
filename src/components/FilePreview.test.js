import { mount } from '@vue/test-utils'
import { describe, expect, it } from 'vitest'

import FilePreview from './FilePreview.vue'

function mountFile(overrides) {
  return mount(FilePreview, {
    props: {
      file: {
        name: 'qa.bin',
        size: 1024,
        type: 'application/octet-stream',
        uploading: true,
        ...overrides
      }
    }
  })
}

describe('FilePreview upload status', () => {
  it('shows percent and elapsed time while uploading', () => {
    const wrapper = mountFile({ uploadProgress: 42, uploadElapsedSeconds: 3 })

    expect(wrapper.get('.upload-status').text()).toBe('上传中 42% · 3 秒')
  })

  it('switches to processing after the upload reaches 100 percent', () => {
    const wrapper = mountFile({ uploadProgress: 100, uploadElapsedSeconds: 22 })

    expect(wrapper.get('.upload-status').text()).toBe('处理中 · 22 秒')
  })
})
