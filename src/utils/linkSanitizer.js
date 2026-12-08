// 占位域名（示例/本地）在模型回答里出现时，通常是编造的链接，无法核实。
const PLACEHOLDER_HOSTS = [
  'example.com',
  'example.org',
  'example.net',
  'localhost',
  '127.0.0.1',
  '0.0.0.0'
]

// 前置 `!` 的图片语法交给 markdown 图片渲染器处理（远程图片另有降级逻辑），
// 这里只处理普通链接，避免把 `![alt](url)` 误降级为纯文本。
const MARKDOWN_LINK_RE = /(!?)\[([^\]]+)\]\(([^)\s]+)(?:\s+"[^"]*")?\)/g

export function isPlaceholderUrl(rawUrl) {
  if (!rawUrl || typeof rawUrl !== 'string') return false
  let host
  try {
    host = new URL(rawUrl.trim(), 'http://placeholder.invalid').hostname.toLowerCase()
  } catch {
    return false
  }
  return PLACEHOLDER_HOSTS.some(
    placeholder => host === placeholder || host.endsWith(`.${placeholder}`)
  )
}

/**
 * 把指向占位域名的 Markdown 链接降级为纯文本，避免用户点到无法核实的来源。
 * 其他链接保持原样。
 */
export function neutralizePlaceholderLinks(content) {
  if (!content || typeof content !== 'string') return content || ''
  return content.replace(MARKDOWN_LINK_RE, (match, bang, text, url) => {
    if (bang) return match
    return isPlaceholderUrl(url) ? `${text}（来源链接不可用）` : match
  })
}
