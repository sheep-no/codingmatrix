import { describe, expect, it } from 'vitest'
import { normalizeServerTimestamp, parseServerTimestamp } from './time'

describe('server timestamp parsing', () => {
  it('treats a database timestamp without a zone as UTC', () => {
    expect(parseServerTimestamp('2026-12-01 14:32:23').toISOString()).toBe(
      '2026-12-01T14:32:23.000Z'
    )
  })

  it('converts an explicit offset to UTC', () => {
    expect(parseServerTimestamp('2026-12-01T22:32:23+08:00').toISOString()).toBe(
      '2026-12-01T14:32:23.000Z'
    )
  })

  it('normalises values before storing them in the conversation cache', () => {
    expect(normalizeServerTimestamp('2026-12-01 14:32:23')).toBe(
      '2026-12-01T14:32:23.000Z'
    )
  })

  it('returns null for empty and invalid values', () => {
    expect(parseServerTimestamp('')).toBeNull()
    expect(parseServerTimestamp('not-a-date')).toBeNull()
  })
})
