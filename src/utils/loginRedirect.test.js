import { beforeEach, describe, expect, it } from 'vitest'
import {
  consumeLoginRedirect,
  normalizeLoginRedirect,
  rememberLoginRedirect,
} from './loginRedirect'

describe('登录后回跳路径', () => {
  beforeEach(() => {
    sessionStorage.clear()
  })

  it('只接受站内绝对路径', () => {
    expect(normalizeLoginRedirect('/chart-editor?tab=1')).toBe('/chart-editor?tab=1')
    expect(normalizeLoginRedirect('https://evil.example.com')).toBe('')
    expect(normalizeLoginRedirect('//evil.example.com')).toBe('')
    expect(normalizeLoginRedirect('/\\evil.example.com')).toBe('')
    expect(normalizeLoginRedirect('chart-editor')).toBe('')
  })

  it('记住并消费一次回跳目标', () => {
    rememberLoginRedirect('/chart-editor')

    expect(consumeLoginRedirect()).toBe('/chart-editor')
    expect(consumeLoginRedirect()).toBe('')
  })

  it('非法路径会清除旧目标', () => {
    rememberLoginRedirect('/settings')
    rememberLoginRedirect('https://evil.example.com')

    expect(consumeLoginRedirect()).toBe('')
  })
})
