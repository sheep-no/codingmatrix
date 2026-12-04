export const TOOL_ROUTE_ALIASES = {
  '/docker': 'dockerConfig',
  '/docker-config': 'dockerConfig',
  '/nginx': 'nginxConfig',
  '/nginx-config': 'nginxConfig',
  '/virtual': 'virtualGirl',
  '/girl': 'virtualGirl',
  '/virtual-girl': 'virtualGirl',
  '/task-queue': 'taskQueue',
  '/queue': 'taskQueue',
  '/tasks': 'taskQueue',
  '/search': 'searchHistory',
  '/search-history': 'searchHistory'
}

export function toolFromQuery(query) {
  const value = query && typeof query === 'object' ? query.tool : ''
  return Object.values(TOOL_ROUTE_ALIASES).includes(value) ? value : null
}
