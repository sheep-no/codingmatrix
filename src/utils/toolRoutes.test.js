import { describe, expect, it } from 'vitest'
import { TOOL_ROUTE_ALIASES, toolFromQuery } from './toolRoutes'

describe('toolFromQuery', () => {
  it('accepts known tool names from deep links', () => {
    expect(toolFromQuery({ tool: 'dockerConfig' })).toBe('dockerConfig')
    expect(toolFromQuery({ tool: 'taskQueue' })).toBe('taskQueue')
  })

  it('ignores unknown or missing tool values', () => {
    expect(toolFromQuery({ tool: 'unknown' })).toBeNull()
    expect(toolFromQuery({})).toBeNull()
    expect(toolFromQuery(null)).toBeNull()
  })

  it('maps each alias to a mounted tool', () => {
    expect(new Set(Object.values(TOOL_ROUTE_ALIASES))).toEqual(
      new Set(['dockerConfig', 'nginxConfig', 'virtualGirl', 'taskQueue', 'searchHistory'])
    )
  })

  it('supports the documented and user-facing direct tool paths', () => {
    expect(TOOL_ROUTE_ALIASES['/docker-config']).toBe('dockerConfig')
    expect(TOOL_ROUTE_ALIASES['/nginx-config']).toBe('nginxConfig')
    expect(TOOL_ROUTE_ALIASES['/virtual-girl']).toBe('virtualGirl')
    expect(TOOL_ROUTE_ALIASES['/tasks']).toBe('taskQueue')
    expect(TOOL_ROUTE_ALIASES['/search-history']).toBe('searchHistory')
  })
})
