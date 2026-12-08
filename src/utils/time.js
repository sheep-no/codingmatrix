const DATE_TIME_WITHOUT_ZONE = /^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}/

export function parseServerTimestamp(value) {
  if (!value) return null
  if (value instanceof Date) return Number.isNaN(value.getTime()) ? null : value

  const text = String(value).trim()
  if (!text) return null

  // SQLite returns UTC without an offset; normalise before parsing so the
  // browser does not treat it as local time.
  const normalized =
    DATE_TIME_WITHOUT_ZONE.test(text) && !/(?:Z|[+-]\d{2}:?\d{2})$/i.test(text)
      ? `${text.replace(' ', 'T')}Z`
      : text

  const date = new Date(normalized)
  return Number.isNaN(date.getTime()) ? null : date
}

export function normalizeServerTimestamp(value) {
  const date = parseServerTimestamp(value)
  return date ? date.toISOString() : value
}
