import { mount, flushPromises } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const apiMock = vi.hoisted(() => ({
  kolors: {
    textToImage: vi.fn(),
    imageToImage: vi.fn(),
    getHistory: vi.fn(),
    deleteHistory: vi.fn(),
    clearHistory: vi.fn(),
    getResourceBlob: vi.fn()
  }
}))

const apiKeyMock = vi.hoisted(() => ({
  hasSiliconflowKey: true,
  siliconflowKey: { token: 'fixture' },
  ensureKeysLoaded: vi.fn()
}))

const confirmMock = vi.hoisted(() => vi.fn())

vi.mock('vue-router', () => ({ useRouter: () => ({ push: vi.fn() }) }))
vi.mock('@/stores/apikey', () => ({ useApiKeyStore: () => apiKeyMock }))
vi.mock('@/utils/api/index', () => ({ api: apiMock }))
vi.mock('element-plus', () => ({ ElMessageBox: { confirm: confirmMock } }))
import ImageGenerate from './ImageGenerate.vue'

describe('ImageGenerate interaction', () => {
  let wrapper
  beforeEach(() => {
    sessionStorage.clear()
    vi.clearAllMocks()
    apiKeyMock.hasSiliconflowKey = true
    apiKeyMock.ensureKeysLoaded.mockResolvedValue(true)
    apiMock.kolors.getHistory.mockResolvedValue({ items: [] })
    apiMock.kolors.textToImage.mockResolvedValue({ images: [] })
    apiMock.kolors.imageToImage.mockResolvedValue({ images: [] })
    apiMock.kolors.deleteHistory.mockResolvedValue({ status: 'deleted' })
    apiMock.kolors.clearHistory.mockResolvedValue({ status: 'deleted_all' })
    apiMock.kolors.getResourceBlob.mockResolvedValue(new Blob(['fixture'], { type: 'image/png' }))
    confirmMock.mockResolvedValue('confirm')
    vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:fixture')
    vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {})
    wrapper = mount(ImageGenerate)
  })
  afterEach(() => { wrapper.unmount(); sessionStorage.clear(); vi.useRealTimers(); vi.restoreAllMocks() })

  it('selects styles using native buttons and keeps advanced options collapsed', async () => {
    expect(wrapper.get('details').attributes('open')).toBeUndefined()
    const anime = wrapper.findAll('.style-card').find(button => button.get('.style-name').text() === '动漫')
    expect(wrapper.findAll('.style-card')).toHaveLength(8)
    expect(wrapper.findAll('.style-preview > img')).toHaveLength(8)
    expect(wrapper.findAll('.style-desc')).toHaveLength(8)
    expect(wrapper.get('.style-desc').text()).toBe('真实光影质感')
    await anime.trigger('click')
    expect(anime.element.tagName).toBe('BUTTON')
    expect(anime.attributes('aria-pressed')).toBe('true')
    expect(anime.find('.style-selected-mark').exists()).toBe(true)
    expect(wrapper.get('#image-prompt').attributes('maxlength')).toBeUndefined()
    expect(wrapper.get('#image-resolution').element.value).toBe('720x1280')
    expect(wrapper.get('#image-resolution').find('option').text()).toContain('推荐')
  })

  it('keeps over-limit prompts visible and explains how much to trim', async () => {
    const longPrompt = '画'.repeat(2005)
    await wrapper.get('#image-prompt').setValue(longPrompt)

    expect(wrapper.get('#image-prompt').element.value).toHaveLength(2005)
    expect(wrapper.get('#image-prompt').attributes('aria-invalid')).toBe('true')
    expect(wrapper.get('.char-count').text()).toContain('超出 5 字')
    expect(wrapper.get('.prompt-hint').text()).toContain('请精简 5 字')
    expect(wrapper.get('.btn-generate').element.disabled).toBe(true)
  })

  it('reports unsupported and oversized uploads without enabling generation', async () => {
    await wrapper.findAll('.mode-tab')[1].trigger('click')
    await wrapper.get('#image-prompt').setValue('海边的灯塔')
    const input = wrapper.get('input[type="file"]')
    Object.defineProperty(input.element, 'files', { configurable: true, value: [new File(['text'], 'notes.txt', { type: 'text/plain' })] })
    await input.trigger('change')
    expect(wrapper.get('[role="alert"]').text()).toContain('JPG、PNG 或 WEBP')
    const large = new File(['fixture'], 'large.png', { type: 'image/png' })
    Object.defineProperty(large, 'size', { value: 11 * 1024 * 1024 })
    Object.defineProperty(input.element, 'files', { value: [large] })
    await input.trigger('change')
    expect(wrapper.get('[role="alert"]').text()).toContain('10MB')
    expect(wrapper.get('.btn-generate').element.disabled).toBe(true)
  })

  it('locks generation settings while a request is pending and renders accessible results', async () => {
    await flushPromises()
    let finish
    apiMock.kolors.textToImage.mockReturnValueOnce(new Promise(resolve => { finish = resolve }))
    await wrapper.get('#image-prompt').setValue('海边的灯塔')
    await wrapper.get('.btn-generate').trigger('click')
    expect(wrapper.findAll('.mode-tab, .style-card, .btn-random').every(button => button.element.disabled)).toBe(true)
    expect(wrapper.get('.loading-state').attributes('role')).toBe('status')
    finish({ images: ['/fixture.png'] })
    await flushPromises()
    expect(wrapper.get('.generated-image').attributes('alt')).toBe('生成作品 1')
    expect(wrapper.get('[aria-label="下载图片"]').exists()).toBe(true)
    expect(wrapper.get('.btn-generate').element.disabled).toBe(false)
    expect(apiMock.kolors.textToImage).toHaveBeenCalledOnce()
  })

  it('marks the task complete as soon as the API responds while the image is still loading', async () => {
    await flushPromises()
    let finish
    let resolveBlob
    apiMock.kolors.textToImage.mockReturnValueOnce(new Promise(resolve => { finish = resolve }))
    apiMock.kolors.getResourceBlob.mockReturnValueOnce(new Promise(resolve => { resolveBlob = resolve }))
    await wrapper.get('#image-prompt').setValue('海边的灯塔')
    await wrapper.get('.btn-generate').trigger('click')

    finish({ images: ['kolors_loading.png'] })
    await flushPromises()

    expect(wrapper.get('.task-status').attributes('aria-label')).toBe('已完成')
    expect(wrapper.find('.generated-image').exists()).toBe(false)

    resolveBlob(new Blob(['fixture'], { type: 'image/png' }))
    await flushPromises()

    expect(wrapper.get('.generated-image').attributes('alt')).toBe('生成作品 1')
  })

  it('persists the prompt and restores the canvas after a refresh', async () => {
    await wrapper.get('#image-prompt').setValue('海边的灯塔')
    await flushPromises()
    expect(JSON.parse(sessionStorage.getItem('image-generate-session-v1')).prompt).toBe('海边的灯塔')

    wrapper.unmount()
    sessionStorage.setItem('image-generate-session-v1', JSON.stringify({
      savedAt: Date.now(),
      mode: 'text2img',
      prompt: '海边的灯塔',
      style: 'anime',
      resolution: '512x512',
      steps: 25,
      cfgScale: 7.5,
      denoising: 0.7,
      seed: -1,
      isGenerating: false,
      generatedImages: [{ url: '/saved.png' }],
      lastGeneratedImage: { url: '/saved.png', prompt: '海边的灯塔' },
      originalPrompt: '海边的灯塔',
    }))
    wrapper = mount(ImageGenerate)
    await flushPromises()
    expect(wrapper.get('#image-prompt').element.value).toBe('海边的灯塔')
    expect(wrapper.get('.generated-image').attributes('src')).toBe('/saved.png')
    const anime = wrapper.findAll('.style-card').find(button => button.get('.style-name').text() === '动漫')
    expect(anime.attributes('aria-pressed')).toBe('true')
  })

  it('uses the latest history image on the canvas when no local session exists', async () => {
    wrapper.unmount()
    sessionStorage.clear()
    apiMock.kolors.getHistory.mockResolvedValueOnce({
      items: [{
        id: 9,
        image_id: 'img_9',
        prompt: '雨后的山间公路',
        image_urls: ['kolors_latest.png']
      }]
    })
    wrapper = mount(ImageGenerate)
    await flushPromises()

    expect(apiMock.kolors.getResourceBlob).toHaveBeenCalledWith('kolors_latest.png')
    expect(wrapper.get('.generated-image').attributes('src')).toBe('blob:fixture')
    expect(wrapper.get('#image-prompt').element.value).toBe('雨后的山间公路')
  })

  it('turns a history thumbnail into a retry card after the 8 second timeout', async () => {
    vi.useFakeTimers()
    wrapper.unmount()
    sessionStorage.clear()
    apiMock.kolors.getHistory.mockResolvedValueOnce({
      items: [{ id: 11, image_id: 'img_11', prompt: '等待超时', image_urls: ['kolors_timeout.png'] }]
    })
    apiMock.kolors.getResourceBlob.mockImplementationOnce(() => new Promise(() => {}))
    wrapper = mount(ImageGenerate)
    await flushPromises()

    expect(wrapper.find('.history-skeleton').exists()).toBe(true)
    await vi.advanceTimersByTimeAsync(8000)
    await flushPromises()

    expect(wrapper.get('.history-retry').text()).toBe('加载失败，点击重试')
  })

  it('opens a chosen history item on the canvas', async () => {
    wrapper.unmount()
    sessionStorage.clear()
    apiMock.kolors.getHistory.mockResolvedValueOnce({
      items: [
        { id: 1, image_id: 'img_1', prompt: '第一条', image_urls: ['kolors_one.png'] },
        { id: 2, image_id: 'img_2', prompt: '第二条', image_urls: ['kolors_two.png'] }
      ]
    })
    wrapper = mount(ImageGenerate)
    await flushPromises()

    await wrapper.findAll('.history-preview')[1].trigger('click')
    await flushPromises()

    expect(apiMock.kolors.getResourceBlob).toHaveBeenCalledWith('kolors_two.png')
    expect(wrapper.get('#image-prompt').element.value).toBe('第二条')
    expect(wrapper.get('.generated-image').attributes('src')).toBe('blob:fixture')
  })

  it('asks before clearing all history and keeps it when cancelled', async () => {
    wrapper.unmount()
    sessionStorage.clear()
    apiMock.kolors.getHistory.mockResolvedValueOnce({
      items: [{ id: 1, image_id: 'img_1', prompt: '第一条', image_urls: ['kolors_one.png'] }]
    })
    wrapper = mount(ImageGenerate)
    await flushPromises()

    confirmMock.mockRejectedValueOnce(new Error('cancel'))
    await wrapper.get('.btn-clear').trigger('click')
    await flushPromises()

    expect(confirmMock).toHaveBeenCalledWith(
      '确定要清空全部 1 条历史记录吗？此操作不可恢复。',
      '清空历史',
      expect.objectContaining({ type: 'warning' })
    )
    expect(apiMock.kolors.clearHistory).not.toHaveBeenCalled()

    confirmMock.mockResolvedValueOnce('confirm')
    await wrapper.get('.btn-clear').trigger('click')
    await flushPromises()
    expect(apiMock.kolors.clearHistory).toHaveBeenCalledOnce()
    expect(wrapper.find('.history-item').exists()).toBe(false)
  })

  it('resumes in-flight generation after a refresh from sessionStorage', async () => {
    wrapper.unmount()
    sessionStorage.setItem('image-generate-session-v1', JSON.stringify({
      savedAt: Date.now(),
      mode: 'text2img',
      prompt: '月光下的狐狸',
      style: 'realistic',
      resolution: '512x512',
      steps: 20,
      cfgScale: 7,
      denoising: 0.7,
      seed: -1,
      isGenerating: true,
      generatedImages: [],
      lastGeneratedImage: null,
      originalPrompt: '',
    }))
    let finish
    apiMock.kolors.textToImage.mockReturnValueOnce(new Promise((resolve) => { finish = resolve }))
    wrapper = mount(ImageGenerate)
    await flushPromises()
    expect(wrapper.get('.loading-state').attributes('role')).toBe('status')
    expect(wrapper.get('#image-prompt').element.value).toBe('月光下的狐狸')
    finish({ images: ['/resumed.png'] })
    await flushPromises()
    expect(wrapper.get('.generated-image').attributes('src')).toBe('/resumed.png')
  })

  it('persists protected resource filenames and restores them through the authenticated client', async () => {
    apiMock.kolors.textToImage.mockResolvedValueOnce({
      paths: ['/workspace/generated_images/keep.png']
    })
    await wrapper.get('#image-prompt').setValue('海边的灯塔')
    await wrapper.get('.btn-generate').trigger('click')
    await flushPromises()

    expect(apiMock.kolors.getResourceBlob).toHaveBeenCalledWith('keep.png')
    const saved = JSON.parse(sessionStorage.getItem('image-generate-session-v1'))
    expect(saved.generatedImages).toEqual([{ ref: 'keep.png' }])
    expect(saved.lastGeneratedImage).toMatchObject({ ref: 'keep.png', url: null })

    wrapper.unmount()
    apiMock.kolors.getResourceBlob.mockClear()
    wrapper = mount(ImageGenerate)
    await flushPromises()

    expect(apiMock.kolors.getResourceBlob).toHaveBeenCalledWith('keep.png')
    expect(wrapper.get('.generated-image').attributes('src')).toBe('blob:fixture')
  })

  it('falls back to text-to-image when restoring an img2img session without a file', async () => {
    wrapper.unmount()
    sessionStorage.setItem('image-generate-session-v1', JSON.stringify({
      savedAt: Date.now(),
      mode: 'img2img',
      prompt: '月光下的狐狸',
      style: 'realistic',
      resolution: '512x512',
      steps: 25,
      cfgScale: 7.5,
      denoising: 0.7,
      seed: -1,
      isGenerating: false,
      generatedImages: [{ url: '/saved.png' }],
      lastGeneratedImage: { url: '/saved.png', prompt: '橘猫' },
      originalPrompt: '橘猫',
    }))
    wrapper = mount(ImageGenerate)
    await flushPromises()
    expect(wrapper.get('#image-prompt').element.value).toBe('月光下的狐狸')
    expect(wrapper.get('.mode-tab.active').text()).toContain('文生图')
    expect(wrapper.get('.btn-generate').element.disabled).toBe(false)
  })

  it('syncs api keys before blocking generation on a cold start', async () => {
    apiKeyMock.hasSiliconflowKey = false
    apiKeyMock.ensureKeysLoaded.mockImplementation(async () => {
      apiKeyMock.hasSiliconflowKey = true
      return true
    })
    apiMock.kolors.textToImage.mockResolvedValueOnce({ images: ['/after-sync.png'] })

    await wrapper.get('#image-prompt').setValue('海边的灯塔')
    await wrapper.get('.btn-generate').trigger('click')
    await flushPromises()

    expect(apiKeyMock.ensureKeysLoaded).toHaveBeenCalledOnce()
    expect(apiMock.kolors.textToImage).toHaveBeenCalledOnce()
    expect(wrapper.find('[role="alert"]').exists()).toBe(false)
  })

  it('shows the configuration hint when no api key is available after syncing', async () => {
    apiKeyMock.hasSiliconflowKey = false
    apiKeyMock.ensureKeysLoaded.mockResolvedValue(false)

    await wrapper.get('#image-prompt').setValue('海边的灯塔')
    await wrapper.get('.btn-generate').trigger('click')
    await flushPromises()

    expect(apiKeyMock.ensureKeysLoaded).toHaveBeenCalledOnce()
    expect(apiMock.kolors.textToImage).not.toHaveBeenCalled()
    expect(wrapper.get('[role="alert"]').text()).toContain('请先配置 API Key')
  })

  it('only offers resolutions supported by the Kolors endpoint', async () => {
    const options = wrapper.get('#image-resolution').findAll('option')
    expect(options.map(option => option.element.value)).toEqual([
      '720x1280',
      '1024x1024',
      '768x1024',
      '960x1280',
      '720x1440'
    ])
    expect(wrapper.get('#image-resolution').element.value).toBe('720x1280')
  })

  it('normalizes a legacy unsupported resolution restored from session', async () => {
    wrapper.unmount()
    sessionStorage.setItem('image-generate-session-v1', JSON.stringify({
      savedAt: Date.now(),
      mode: 'text2img',
      prompt: '旧会话',
      resolution: '512x512',
      generatedImages: [],
      lastGeneratedImage: null
    }))
    wrapper = mount(ImageGenerate)
    await flushPromises()

    expect(wrapper.get('#image-resolution').element.value).toBe('720x1280')
  })

  it('keeps history visible when restoring a stale session image fails', async () => {
    wrapper.unmount()
    sessionStorage.setItem('image-generate-session-v1', JSON.stringify({
      savedAt: Date.now(),
      mode: 'text2img',
      prompt: '旧会话',
      resolution: '1024x1024',
      generatedImages: [{ ref: 'missing.png' }],
      lastGeneratedImage: null
    }))
    apiMock.kolors.getResourceBlob.mockImplementation(async (filename) => {
      if (filename === 'missing.png') throw new Error('图片不存在')
      return new Blob(['fixture'], { type: 'image/png' })
    })
    apiMock.kolors.getHistory.mockResolvedValueOnce({
      items: [{ id: 1, image_id: 'img_1', prompt: '服务端历史', image_urls: ['history.png'] }]
    })
    wrapper = mount(ImageGenerate)
    await flushPromises()

    expect(wrapper.get('.history-section').exists()).toBe(true)
    expect(wrapper.findAll('.history-item')).toHaveLength(1)
    expect(wrapper.get('.history-item img').attributes('src')).toBe('blob:fixture')
  })

  it('keeps loadable history items when some resource requests fail', async () => {
    wrapper.unmount()
    sessionStorage.clear()
    apiMock.kolors.getResourceBlob.mockImplementation(async (filename) => {
      if (filename === 'bad.png') throw new Error('限流')
      return new Blob(['fixture'], { type: 'image/png' })
    })
    apiMock.kolors.getHistory.mockResolvedValueOnce({
      items: [
        { id: 1, image_id: 'img_1', prompt: '一', image_urls: ['good-one.png'] },
        { id: 2, image_id: 'img_2', prompt: '二', image_urls: ['bad.png'] },
        { id: 3, image_id: 'img_3', prompt: '三', image_urls: ['good-two.png'] }
      ]
    })
    wrapper = mount(ImageGenerate)
    await flushPromises()

    expect(wrapper.findAll('.history-item')).toHaveLength(3)
    expect(wrapper.findAll('.history-item img')).toHaveLength(2)
    expect(wrapper.get('.history-load-error').text()).toContain('加载失败，点击重试')
    expect(wrapper.get('.btn-retry').text()).toBe('重试加载')
  })

  it('renders history items before their thumbnails finish loading', async () => {
    wrapper.unmount()
    sessionStorage.clear()
    let resolveBlob
    apiMock.kolors.getResourceBlob.mockImplementation(
      () => new Promise(resolve => { resolveBlob = resolve })
    )
    apiMock.kolors.getHistory.mockResolvedValueOnce({
      items: [{ id: 1, image_id: 'img_1', prompt: '慢图', image_urls: ['slow.png'] }]
    })
    wrapper = mount(ImageGenerate)
    await flushPromises()

    expect(wrapper.findAll('.history-item')).toHaveLength(1)
    expect(wrapper.get('.history-loading').exists()).toBe(true)
    expect(wrapper.get('.history-loading').attributes('style')).toContain('--history-hue')
    expect(wrapper.find('.history-item img').exists()).toBe(false)

    resolveBlob(new Blob(['fixture'], { type: 'image/png' }))
    await flushPromises()

    expect(wrapper.find('.history-loading').exists()).toBe(false)
    expect(wrapper.get('.history-item img').attributes('src')).toBe('blob:fixture')
  })

  it('loads the first eight history thumbnails eagerly and defers the rest', async () => {
    wrapper.unmount()
    sessionStorage.clear()
    vi.useFakeTimers()
    apiMock.kolors.getResourceBlob.mockClear()
    apiMock.kolors.getHistory.mockResolvedValueOnce({
      items: Array.from({ length: 10 }, (_, index) => ({
        id: index + 1,
        image_id: `img_${index + 1}`,
        prompt: `历史图 ${index + 1}`,
        image_urls: [`history_${index + 1}.png`]
      }))
    })

    wrapper = mount(ImageGenerate)
    await flushPromises()

    expect(apiMock.kolors.getResourceBlob).toHaveBeenCalledTimes(8)
    expect(wrapper.findAll('.history-item img')).toHaveLength(8)
    expect(wrapper.findAll('.history-loading')).toHaveLength(2)

    await vi.advanceTimersByTimeAsync(150)
    await flushPromises()

    expect(apiMock.kolors.getResourceBlob).toHaveBeenCalledTimes(10)
    expect(wrapper.findAll('.history-item img')).toHaveLength(10)
  })

  it('sends a concrete random seed when the UI value is -1', async () => {
    apiMock.kolors.textToImage.mockResolvedValueOnce({ images: ['/seeded.png'] })
    await wrapper.get('#image-prompt').setValue('海边的灯塔')
    await wrapper.get('.btn-generate').trigger('click')
    await flushPromises()

    const params = apiMock.kolors.textToImage.mock.calls[0][1]
    expect(typeof params.seed).toBe('number')
    expect(params.seed).toBeGreaterThanOrEqual(0)
  })

  it('shows the resolution error and retries with 1024 after an endpoint rejection', async () => {
    apiMock.kolors.textToImage
      .mockRejectedValueOnce(new Error('Invalid image_size "512x512". Supported image_size values: 1024x1024'))
      .mockResolvedValueOnce({ images: ['/fixed.png'] })
    await wrapper.get('#image-prompt').setValue('海边的灯塔')
    await wrapper.get('.btn-generate').trigger('click')
    await flushPromises()

    expect(wrapper.get('[role="alert"]').text()).toContain('Invalid image_size')
    const recovery = wrapper.get('.btn-resolution-recovery')
    expect(recovery.text()).toContain('1024')
    await recovery.trigger('click')
    await flushPromises()

    expect(wrapper.get('#image-resolution').element.value).toBe('1024x1024')
    expect(apiMock.kolors.textToImage).toHaveBeenCalledTimes(2)
    expect(apiMock.kolors.textToImage.mock.calls[1][1]).toMatchObject({ width: 1024, height: 1024 })
    expect(wrapper.get('.generated-image').attributes('src')).toBe('/fixed.png')
  })

  it('explains canvas image failures while keeping the canvas count honest', async () => {
    apiMock.kolors.textToImage.mockResolvedValueOnce({ images: ['/broken.png'] })
    await wrapper.get('#image-prompt').setValue('海边的灯塔')
    await wrapper.get('.btn-generate').trigger('click')
    await flushPromises()

    await wrapper.get('.generated-image').trigger('error')
    expect(wrapper.get('.result-heading').text()).toContain('1 张作品')
    expect(wrapper.get('.image-load-error').text()).toContain('作品图片加载失败')
    expect(wrapper.find('.generated-image').exists()).toBe(false)
  })
})
