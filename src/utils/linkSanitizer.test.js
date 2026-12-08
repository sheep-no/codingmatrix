import { describe, expect, it } from 'vitest'
import { isPlaceholderUrl, neutralizePlaceholderLinks } from './linkSanitizer'

describe('isPlaceholderUrl', () => {
  it('flags placeholder and local hosts', () => {
    expect(isPlaceholderUrl('https://example.com/git-svn-difference')).toBe(true)
    expect(isPlaceholderUrl('https://www.example.org/a')).toBe(true)
    expect(isPlaceholderUrl('http://localhost:3000/x')).toBe(true)
    expect(isPlaceholderUrl('https://127.0.0.1/a')).toBe(true)
  })

  it('keeps real hosts', () => {
    expect(isPlaceholderUrl('https://docs.python.org/3.13/')).toBe(false)
    expect(isPlaceholderUrl('https://example.com.evil.test/a')).toBe(false)
    expect(isPlaceholderUrl('not a url')).toBe(false)
    expect(isPlaceholderUrl(null)).toBe(false)
  })
})

describe('neutralizePlaceholderLinks', () => {
  it('downgrades fabricated placeholder links to plain text', () => {
    const input = '参考 [来源：Git 与 SVN](https://example.com/git-svn-difference) 即可。'
    expect(neutralizePlaceholderLinks(input)).toBe(
      '参考 来源：Git 与 SVN（来源链接不可用） 即可。'
    )
  })

  it('keeps real source links untouched', () => {
    const input = '见 [Python 3.13](https://docs.python.org/3.13/whatsnew/3.13.html)。'
    expect(neutralizePlaceholderLinks(input)).toBe(input)
  })

  it('leaves image syntax untouched so the image renderer can downgrade it', () => {
    const input = '![追踪像素](https://example.com/pixel.gif)'
    expect(neutralizePlaceholderLinks(input)).toBe(input)
  })

  it('handles empty input', () => {
    expect(neutralizePlaceholderLinks('')).toBe('')
    expect(neutralizePlaceholderLinks(null)).toBe('')
  })
})
