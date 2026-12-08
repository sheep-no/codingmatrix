<script setup>
  import { onMounted, onBeforeUnmount, ref } from 'vue'
  import { initTheme } from '@/utils/theme'
  import { useToast } from '@/composables/useToast'
  import ErrorBoundary from '@/components/ErrorBoundary.vue'
  import AppLoading from '@/components/AppLoading.vue'
  import router from '@/router'

  const isLoading = ref(true)
  const initializationStatus = ref('loading')
  const initializationError = ref('')
  const appLoadingRef = ref(null)
  const { error: showError } = useToast()

  // 初始化兜底超时：任何依赖挂起都不能让全屏遮罩永久拦截交互。
  const INIT_TIMEOUT_MS = 10000
  const RATE_LIMIT_NOTIFY_INTERVAL_MS = 3000
  let initializeAttempt = 0
  let lastRateLimitAt = 0

  const handleSessionExpired = (event) => {
    showError(event?.detail?.message || '会话已过期，请重新登录')
    const current = router.currentRoute.value
    if (current.meta?.requiresAuth) {
      router.push({
        name: 'home',
        query: { redirect: current.fullPath, login_required: '1' }
      })
    }
  }

  const handleRateLimited = (event) => {
    const now = Date.now()
    if (now - lastRateLimitAt < RATE_LIMIT_NOTIFY_INTERVAL_MS) return
    lastRateLimitAt = now

    const retryAfter = Number(event?.detail?.retryAfter)
    const waitHint = Number.isFinite(retryAfter) && retryAfter > 0
      ? `，请 ${retryAfter} 秒后重试`
      : '，请稍后重试'
    showError(`请求过于频繁${waitHint}`)
  }

  const initialize = async (isRetry = false) => {
    const attempt = ++initializeAttempt
    isLoading.value = true
    initializationStatus.value = 'loading'
    initializationError.value = ''
    initTheme()
    let timer = null
    try {
      const initialization = isRetry && window.__retryAppInitialization
        ? window.__retryAppInitialization()
        : window.__appInitialization
      const timeout = new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error('应用初始化超时，请重试')), INIT_TIMEOUT_MS)
      })
      await Promise.race([Promise.resolve(initialization || undefined), timeout])
      if (attempt !== initializeAttempt) return
      initializationStatus.value = 'ready'
      isLoading.value = false
    } catch (error) {
      if (attempt !== initializeAttempt) return
      initializationStatus.value = 'error'
      initializationError.value = error?.message || '应用初始化失败，请重试。'
      // 失败时必须卸载遮罩，否则它会吞掉页面所有点击，用户无法重新登录或切换账号。
      isLoading.value = false
      showError(initializationError.value)
    } finally {
      if (timer) clearTimeout(timer)
    }
  }

  onMounted(() => {
    initialize()
    window.addEventListener('session-expired', handleSessionExpired)
    window.addEventListener('api-rate-limited', handleRateLimited)
  })
  onBeforeUnmount(() => {
    appLoadingRef.value?.reset()
    window.removeEventListener('session-expired', handleSessionExpired)
    window.removeEventListener('api-rate-limited', handleRateLimited)
  })
</script>

<template>
  <div id="app" class="app-container" role="application" aria-label="CodingMatrix">
    <AppLoading
      ref="appLoadingRef"
      :visible="isLoading"
      :status="initializationStatus"
      :error="initializationError"
      @retry="initialize(true)"
    />
    <ErrorBoundary component-name="主应用">
      <router-view />
    </ErrorBoundary>
  </div>
</template>

<style scoped>
  .app-container {
    width: 100%;
    height: 100dvh;
    background: var(--gradient-bg, var(--bg-secondary));
    overflow: hidden;
    display: flex;
    flex-direction: column;
  }
</style>
