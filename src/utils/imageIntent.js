export const IMAGE_SESSION_KEY = 'image-generate-session-v1'

const IMAGE_REQUEST_PATTERNS = [
  /生成(?:一|1)?(?:张|幅|个)?(?:图片|图像|图)/,
  /画(?:一|1)?(?:张|幅|个)/,
  /画(?:图片|图像|图)/,
  /绘制(?:一|1)?(?:张|幅|个)/,
  /绘制(?:图片|图像|图)/,
  /(?:来|出)(?:一|1)?(?:张|幅)[^。！？\n]{0,50}?(?:图片|图像|图)/
]

const QUESTION_HINTS = [
  '怎么', '如何', '为什么', '什么是', '教程', '原理', '区别', '能不能教',
  '代码', '脚本', '函数', '接口', '实现', '算法'
]

const LEADING_FILLERS = /^(?:请|帮我|帮忙|麻烦|给我|我想|想要|我要)\s*/
const LEADING_ACTION = /^(?:生成|绘制|画|来|出)\s*(?:一|1)?\s*(?:张|幅|个)?\s*(?:图片|图像|图)?\s*[:：,，]?\s*/

export function isImageGenerationRequest(text) {
  const content = typeof text === 'string' ? text.trim() : ''
  if (!content || content.length > 2000) return false
  if (QUESTION_HINTS.some(hint => content.includes(hint))) return false
  return IMAGE_REQUEST_PATTERNS.some(pattern => pattern.test(content))
}

export function extractImagePrompt(text) {
  const content = typeof text === 'string' ? text.trim() : ''
  if (!isImageGenerationRequest(content)) return ''
  const stripped = content.replace(LEADING_FILLERS, '').replace(LEADING_ACTION, '').trim()
  return stripped || content
}

export function stageImageGeneration(prompt, storage = sessionStorage) {
  const text = typeof prompt === 'string' ? prompt.trim() : ''
  if (!text) return false
  try {
    storage.setItem(IMAGE_SESSION_KEY, JSON.stringify({
      savedAt: Date.now(),
      mode: 'text2img',
      prompt: text,
      isGenerating: false
    }))
    return true
  } catch {
    return false
  }
}
