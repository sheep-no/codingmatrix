import { createRouter, createWebHistory } from 'vue-router'
import { useUserStore } from '../stores/user.js'

// 旧入口迁移到智能体工作台时带上提示，避免用户以为链接失效。
const legacyAgentRedirect = notice => to => ({
  path: '/agent',
  query: { ...to.query, notice }
})

const router = createRouter({
  history: createWebHistory(import.meta.env.BASE_URL),
  routes: [
    {
      path: '/',
      name: 'home',
      component: () => import('../components/index.vue'),
      meta: { public: true }
    },
    {
      path: '/project-generate',
      redirect: legacyAgentRedirect('project-generate')
    },
    {
      path: '/projects',
      redirect: legacyAgentRedirect('projects')
    },
    {
      path: '/code-review',
      redirect: legacyAgentRedirect('code-review')
    },
    {
      path: '/workflow',
      name: 'workflow',
      component: () => import('../views/Workflow.vue'),
      meta: { requiresAuth: true }
    },
    {
      path: '/ppt-generate',
      name: 'ppt-generate',
      component: () => import('../views/PPTGenerate.vue'),
      meta: { requiresAuth: true }
    },
    {
      path: '/ppt',
      redirect: '/ppt-generate'
    },
    {
      path: '/ppt-preview/:id',
      name: 'ppt-preview',
      component: () => import('../views/PPTPreview.vue'),
      meta: { requiresAuth: true }
    },
    {
      path: '/image-generate',
      name: 'image-generate',
      component: () => import('../views/ImageGenerate.vue'),
      meta: { requiresAuth: true }
    },
    {
      path: '/agent',
      name: 'agent-dashboard',
      alias: '/projects',
      component: () => import('../views/AgentDashboard.vue'),
      meta: { requiresAuth: true }
    },
    {
      path: '/kolors',
      name: 'kolors',
      component: () => import('../views/ImageGenerate.vue'),
      meta: { requiresAuth: true }
    },
    {
      path: '/aicloud',
      redirect: '/capabilities'
    },
    {
      path: '/github-config',
      redirect: '/settings?tab=github'
    },
    {
      path: '/settings',
      name: 'settings',
      component: () => import('../views/Settings.vue'),
      meta: { requiresAuth: true }
    },
    {
      path: '/admin',
      name: 'admin',
      component: () => import('../components/AdminPanel.vue'),
      meta: { requiresAuth: true, requiresSuper: true }
    },
    {
      path: '/admin/dashboard',
      name: 'admin-dashboard',
      component: () => import('../views/AdminDashboard.vue'),
      meta: { requiresAuth: true, requiresSuper: true, requiresSuperAdmin: true }
    },
    {
      path: '/docs',
      name: 'docs',
      component: () => import('../views/Docs.vue'),
      meta: { requiresAuth: true }
    },
    {
      path: '/chart-editor',
      name: 'chart-editor',
      component: () => import('../views/ChartEditorPage.vue'),
      meta: { requiresAuth: true }
    },
    {
      path: '/capabilities',
      name: 'capabilities',
      component: () => import('../views/CapabilityCenter.vue'),
      meta: { requiresAuth: true }
    },
    {
      path: '/:pathMatch(.*)*',
      name: 'NotFound',
      redirect: '/'
    }
  ]
})

export function resolveRouteAccess(to, token, permissionLevel) {
  if (to.meta.requiresAuth && !token) {
    return { name: 'home', query: { redirect: to.fullPath } }
  }

  if (to.meta.requiresSuper && !['admin', 'superadmin'].includes(permissionLevel)) {
    return { name: 'home' }
  }

  // 仅超级管理员可访问的页面：管理员降级到管理台，其余回首页
  if (to.meta.requiresSuperAdmin && permissionLevel !== 'superadmin') {
    return permissionLevel === 'admin' ? { name: 'admin' } : { name: 'home' }
  }

  return true
}

// 路由守卫：认证 + 权限验证 (v5.0.2 修复：从 Pinia store 读取 token)
router.beforeEach(async (to, from, next) => {
  const userStore = useUserStore()
  // 冷启动时浏览器只有 refresh cookie，access token 需要异步换取。
  // 需要鉴权的路由必须先等会话恢复，否则会被误判未登录而跳回首页。
  if (to.meta.requiresAuth) {
    await userStore.ensureSession()
  }
  const token = userStore.getAccessToken() || localStorage.getItem('access_token')
  const permissionLevel = userStore.permissionLevel || localStorage.getItem('permission_level')
  const access = resolveRouteAccess(to, token, permissionLevel)
  next(access === true ? undefined : access)
})

export default router
