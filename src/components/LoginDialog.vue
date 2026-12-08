<script setup>
  import { ref, computed, watch, nextTick, onMounted, onBeforeUnmount } from 'vue'
  import { useAuth } from '@/composables/useAuth'

  const props = defineProps({
    visible: { type: Boolean, default: false }
  })

  const emit = defineEmits(['close', 'success'])

  const { login } = useAuth()

  const loginForm = ref({ email: '', password: '' })
  const isLoggingIn = ref(false)
  const loginError = ref('')
  const emailFocused = ref(false)
  const passwordFocused = ref(false)
  const showPassword = ref(false)
  const rememberMe = ref(false)
  let previouslyFocused = null

  const showLoginDialog = computed({
    get: () => props.visible,
    set: val => {
      if (!val) emit('close')
    }
  })

  function closeLoginModal() {
    loginError.value = ''
    loginForm.value.email = ''
    loginForm.value.password = ''
    emailFocused.value = false
    passwordFocused.value = false
    showPassword.value = false
    emit('close')
  }

  function handleKeydown(event) {
    if (!props.visible || event.key !== 'Escape') return
    event.preventDefault()
    closeLoginModal()
  }

  watch(
    () => props.visible,
    async visible => {
      if (visible) {
        previouslyFocused = document.activeElement
        await nextTick()
        document.querySelector('.login-form input')?.focus()
        return
      }
      if (previouslyFocused?.isConnected) {
        previouslyFocused.focus()
      }
      previouslyFocused = null
    }
  )

  onMounted(() => document.addEventListener('keydown', handleKeydown))
  onBeforeUnmount(() => document.removeEventListener('keydown', handleKeydown))

  async function handleLogin() {
    if (!loginForm.value.email || !loginForm.value.password) {
      loginError.value = '请填写邮箱和密码'
      return
    }

    isLoggingIn.value = true
    loginError.value = ''

    const result = await login(loginForm.value.email, loginForm.value.password)
    isLoggingIn.value = false

    if (result.success) {
      emit('success')
      closeLoginModal()
    } else {
      loginError.value = result.error || '登录失败'
    }
  }
</script>

<template>
  <Teleport to="body">
    <Transition name="modal-fade">
      <div v-if="showLoginDialog" class="login-modal" @click.self="closeLoginModal">
        <div
          class="login-form"
          role="dialog"
          aria-modal="true"
          aria-labelledby="login-dialog-title"
        >
          <div class="login-header">
            <div class="login-logo">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
                <path d="M20 21v-2a4 4 0 0 0-4-4H8a4 4 0 0 0-4 4v2" />
                <circle cx="12" cy="7" r="4" />
              </svg>
            </div>
            <h3 id="login-dialog-title">欢迎回来</h3>
            <p>登录你的账户</p>
          </div>

          <div class="login-body">
            <div class="input-group" :class="{ focused: emailFocused, filled: loginForm.email }">
              <div class="input-icon">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
                  <path
                    d="M4 4h16c1.1 0 2 .9 2 2v12c0 1.1-.9 2-2 2H4c-1.1 0-2-.9-2-2V6c0-1.1.9-2 2-2z"
                  />
                  <polyline points="22,6 12,13 2,6" />
                </svg>
              </div>
              <input
                v-model="loginForm.email"
                type="email"
                placeholder=" "
                autocomplete="email"
                @focus="emailFocused = true"
                @blur="emailFocused = false"
              />
              <label>邮箱地址</label>
            </div>

            <div
              class="input-group has-toggle"
              :class="{ focused: passwordFocused, filled: loginForm.password }"
            >
              <div class="input-icon">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
                  <rect x="3" y="11" width="18" height="11" rx="2" ry="2" />
                  <path d="M7 11V7a5 5 0 0 1 10 0v4" />
                </svg>
              </div>
              <input
                v-model="loginForm.password"
                :type="showPassword ? 'text' : 'password'"
                placeholder=" "
                autocomplete="current-password"
                @focus="passwordFocused = true"
                @blur="passwordFocused = false"
                @keyup.enter="handleLogin"
              />
              <button
                type="button"
                class="password-toggle"
                :aria-label="showPassword ? '隐藏密码' : '显示密码'"
                :aria-pressed="showPassword"
                @click="showPassword = !showPassword"
              >
                <svg v-if="showPassword" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
                  <path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19M1 1l22 22" />
                </svg>
                <svg v-else viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
                  <path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8S1 12 1 12z" />
                  <circle cx="12" cy="12" r="3" />
                </svg>
              </button>
              <label>密码</label>
            </div>

            <div class="login-options">
              <label class="remember-me">
                <input v-model="rememberMe" type="checkbox" />
                <span class="checkmark"></span>
                <span>记住我</span>
              </label>
              <a href="#" class="forgot-link">忘记密码？</a>
            </div>
            <p class="login-help">没有账号？请联系管理员开通。</p>
          </div>

          <p v-if="loginError" class="error-message">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
              <circle cx="12" cy="12" r="10" />
              <line x1="12" y1="8" x2="12" y2="12" />
              <line x1="12" y1="16" x2="12.01" y2="16" />
            </svg>
            {{ loginError }}
          </p>

          <div class="login-footer">
            <button class="btn-cancel" @click="closeLoginModal">取消</button>
            <button class="btn-login" :disabled="isLoggingIn" @click="handleLogin">
              <span v-if="!isLoggingIn">登录</span>
              <span v-else class="loading">
                <svg class="spinner" viewBox="0 0 24 24">
                  <circle
                    cx="12"
                    cy="12"
                    r="10"
                    stroke="currentColor"
                    stroke-width="3"
                    fill="none"
                    stroke-dasharray="31.4 31.4"
                  />
                </svg>
                登录中...
              </span>
            </button>
          </div>

        </div>
      </div>
    </Transition>
  </Teleport>
</template>

<style scoped>
  .login-modal {
    position: fixed;
    inset: 0;
    background: rgba(0, 0, 0, 0.6);
    display: flex;
    align-items: center;
    justify-content: center;
    z-index: 1000;
    backdrop-filter: blur(4px);
    overflow-y: auto;
  }

  .login-form {
    background: var(--bg-primary);
    border: 1px solid var(--border-color);
    border-radius: var(--radius-dialog);
    width: 90%;
    max-width: 400px;
    padding: 32px;
    box-shadow: var(--shadow-overlay);
    color: var(--text-primary);
    animation: modalSlideIn 0.3s ease-out;
  }

  @keyframes modalSlideIn {
    from {
      opacity: 0;
      transform: translateY(-20px) scale(0.95);
    }
    to {
      opacity: 1;
      transform: translateY(0) scale(1);
    }
  }

  .login-header {
    text-align: center;
    margin-bottom: 24px;
  }

  .login-logo {
    width: 64px;
    height: 64px;
    background: linear-gradient(135deg, var(--color-primary-600), var(--color-primary-500));
    border-radius: 16px;
    display: flex;
    align-items: center;
    justify-content: center;
    margin: 0 auto 16px;
  }

  .login-logo svg {
    width: 32px;
    height: 32px;
    color: white;
  }

  .login-header h3 {
    margin: 0 0 4px;
    font-size: 20px;
    color: var(--text-primary);
  }

  .login-header p {
    margin: 0;
    font-size: 14px;
    color: var(--text-secondary);
  }

  .input-group {
    position: relative;
    margin-bottom: 20px;
  }

  .input-group .input-icon {
    position: absolute;
    left: 12px;
    top: 50%;
    transform: translateY(-50%);
    width: 20px;
    height: 20px;
    color: var(--text-tertiary);
    pointer-events: none;
    transition: color 0.2s;
  }

  .input-group.focused .input-icon {
    color: var(--color-primary-500);
  }

  .input-group input {
    width: 100%;
    height: 48px;
    padding: 0 12px 0 44px;
    border: 1px solid var(--border-color);
    border-radius: 8px;
    background: var(--bg-tertiary);
    color: var(--text-primary);
    font-size: 14px;
    transition:
      border-color 0.2s,
      box-shadow 0.2s;
  }

  .input-group.has-toggle input {
    padding-right: 46px;
  }

  .password-toggle {
    position: absolute;
    right: 6px;
    top: 50%;
    transform: translateY(-50%);
    display: flex;
    align-items: center;
    justify-content: center;
    width: 32px;
    height: 32px;
    min-width: 32px;
    min-height: 32px;
    padding: 0;
    border: none;
    border-radius: 6px;
    background: transparent;
    color: var(--text-tertiary);
    cursor: pointer;
  }

  .password-toggle:hover {
    background: var(--bg-primary);
    color: var(--text-primary);
  }

  .password-toggle svg {
    width: 18px;
    height: 18px;
  }

  .input-group.focused input {
    border-color: var(--color-primary-500);
    box-shadow: 0 0 0 3px rgba(var(--color-primary-rgb, 59, 130, 246), 0.2);
    outline: none;
  }

  .input-group label {
    position: absolute;
    left: 44px;
    top: 50%;
    transform: translateY(-50%);
    color: var(--text-tertiary);
    font-size: 14px;
    pointer-events: none;
    transition: all 0.2s ease-out;
    background: transparent;
  }

  .input-group.focused label,
  .input-group.filled label {
    top: -8px;
    left: 12px;
    font-size: 12px;
    color: var(--color-primary-500);
    background: var(--bg-primary);
    padding: 0 4px;
  }

  .login-options {
    display: flex;
    justify-content: space-between;
    align-items: center;
    margin-bottom: 16px;
  }

  .login-help {
    margin: 0 0 4px;
    font-size: 12px;
    color: var(--text-tertiary);
  }

  .remember-me {
    display: flex;
    align-items: center;
    gap: 6px;
    cursor: pointer;
    font-size: 14px;
    color: var(--text-secondary);
  }

  .forgot-link {
    font-size: 14px;
    color: var(--color-primary-500);
    text-decoration: none;
  }

  .forgot-link:hover {
    text-decoration: underline;
  }

  .error-message {
    display: flex;
    align-items: center;
    gap: 8px;
    color: var(--color-danger-500);
    font-size: 13px;
    margin: 12px 0;
  }

  .error-message svg {
    width: 16px;
    height: 16px;
    flex-shrink: 0;
  }

  .login-footer {
    display: flex;
    gap: 12px;
    margin-top: 20px;
  }

  .login-footer button {
    flex: 1;
    padding: 10px 16px;
    border: none;
    border-radius: 8px;
    font-size: 14px;
    font-weight: 500;
    cursor: pointer;
    transition:
      background 0.2s,
      transform 0.1s;
  }

  .btn-cancel {
    background: var(--bg-secondary);
    color: var(--text-primary);
    border: 1px solid var(--border-color);
  }

  .btn-cancel:hover {
    background: var(--bg-tertiary);
  }

  .btn-login {
    background: linear-gradient(135deg, var(--color-primary-600), var(--color-primary-500));
    color: white;
  }

  .btn-login:hover:not(:disabled) {
    transform: translateY(-1px);
    box-shadow: 0 4px 12px rgba(var(--color-primary-rgb, 59, 130, 246), 0.3);
  }

  .btn-login:disabled {
    opacity: 0.6;
    cursor: not-allowed;
  }

  .login-footer .loading {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 8px;
  }

  .spinner {
    width: 16px;
    height: 16px;
    animation: spin 1s linear infinite;
  }

  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }

  .login-divider {
    display: flex;
    align-items: center;
    gap: 12px;
    margin: 24px 0;
    color: var(--text-tertiary);
    font-size: 14px;
  }

  .login-divider::before,
  .login-divider::after {
    content: '';
    flex: 1;
    height: 1px;
    background: var(--border-color);
  }

  .social-login {
    display: flex;
    gap: 12px;
  }

  .btn-social {
    flex: 1;
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 8px;
    padding: 10px;
    border: 1px solid var(--border-color);
    border-radius: 8px;
    background: var(--bg-secondary);
    color: var(--text-primary);
    font-size: 14px;
    cursor: pointer;
    transition: background 0.2s;
  }

  .btn-social:hover {
    background: var(--bg-tertiary);
  }

  .btn-social svg {
    width: 20px;
    height: 20px;
  }

  .modal-fade-enter-active,
  .modal-fade-leave-active {
    transition: opacity 0.2s ease;
  }

  .modal-fade-enter-from,
  .modal-fade-leave-to {
    opacity: 0;
  }
</style>
