const LOGIN_REDIRECT_KEY = 'codingmatrix_login_redirect'
const MAX_REDIRECT_LENGTH = 2048

export function normalizeLoginRedirect(value) {
  if (typeof value !== 'string') return ''
  const target = value.trim()
  if (!target.startsWith('/') || target.startsWith('//') || target.startsWith('/\\')) {
    return ''
  }
  if (target.length > MAX_REDIRECT_LENGTH) return ''
  return target
}

export function rememberLoginRedirect(value) {
  const target = normalizeLoginRedirect(value)
  try {
    if (target) {
      sessionStorage.setItem(LOGIN_REDIRECT_KEY, target)
    } else {
      sessionStorage.removeItem(LOGIN_REDIRECT_KEY)
    }
  } catch {
    // sessionStorage 不可用时仍允许当前登录流程继续。
  }
  return target
}

export function consumeLoginRedirect() {
  try {
    const target = normalizeLoginRedirect(sessionStorage.getItem(LOGIN_REDIRECT_KEY))
    sessionStorage.removeItem(LOGIN_REDIRECT_KEY)
    return target
  } catch {
    return ''
  }
}
