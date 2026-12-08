import { afterEach, describe, expect, it, vi } from 'vitest'
import { extractImagePrompt, isImageGenerationRequest, stageImageGeneration } from './imageIntent'

describe('聊天绘画意图识别', () => {
  afterEach(() => {
    sessionStorage.clear()
    vi.useRealTimers()
  })

  it.each([
    '生成一张图片：赛博朋克城市',
    '帮我画一幅雪山日出',
    '绘制一张水彩风格的猫咪',
    '来一张海边灯塔的图'
  ])('识别明确的绘画请求：%s', text => {
    expect(isImageGenerationRequest(text)).toBe(true)
  })

  it.each([
    '如何生成图片？',
    '图片生成的原理是什么',
    '帮我看看这张图片',
    '写一段生成图片的代码',
    ''
  ])('排除提问和普通对话：%s', text => {
    expect(isImageGenerationRequest(text)).toBe(false)
  })

  it('抽取提示词并去掉指令前缀', () => {
    expect(extractImagePrompt('帮我画一幅雪山日出')).toBe('雪山日出')
    expect(extractImagePrompt('生成一张图片：赛博朋克城市')).toBe('赛博朋克城市')
    expect(extractImagePrompt('这不是绘画请求')).toBe('')
  })

  it('把提示词写入绘画会话供页面预填', () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date('2026-11-29T00:00:00Z'))

    expect(stageImageGeneration('雪山日出')).toBe(true)
    expect(JSON.parse(sessionStorage.getItem('image-generate-session-v1'))).toMatchObject({
      prompt: '雪山日出',
      mode: 'text2img',
      isGenerating: false
    })
  })

  it('存储不可用时返回 false', () => {
    const storage = { setItem: vi.fn(() => { throw new Error('quota') }) }
    expect(stageImageGeneration('雪山日出', storage)).toBe(false)
  })
})
