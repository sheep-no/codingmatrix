import { mount } from '@vue/test-utils'
import { nextTick } from 'vue'
import { afterEach, describe, expect, it, vi } from 'vitest'

vi.mock('@/composables/useAuth', () => ({
  useAuth: () => ({ login: vi.fn() })
}))

import LoginDialog from './LoginDialog.vue'

let wrapper
let trigger

afterEach(() => {
  wrapper?.unmount()
  trigger?.remove()
  wrapper = null
  trigger = null
})

describe('登录弹窗键盘操作', () => {
  it('打开时聚焦邮箱输入框，Esc 关闭后焦点回到触发按钮', async () => {
    trigger = document.createElement('button')
    trigger.textContent = '登录'
    document.body.appendChild(trigger)
    trigger.focus()

    wrapper = mount(LoginDialog, {
      attachTo: document.body,
      props: { visible: false },
      global: { stubs: { Teleport: true } }
    })

    await wrapper.setProps({ visible: true })
    await nextTick()

    expect(document.activeElement).toBe(wrapper.get('.login-form input').element)

    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', cancelable: true }))
    expect(wrapper.emitted('close')).toHaveLength(1)

    await wrapper.setProps({ visible: false })
    await nextTick()

    expect(document.activeElement).toBe(trigger)
  })

  it('支持密码显隐，并隐藏未接入的第三方登录', async () => {
    wrapper = mount(LoginDialog, {
      attachTo: document.body,
      props: { visible: true },
      global: { stubs: { Teleport: true } }
    })

    const password = wrapper.get('.input-group.has-toggle input')
    expect(password.attributes('type')).toBe('password')
    expect(wrapper.find('.social-login').exists()).toBe(false)

    await wrapper.get('.password-toggle').trigger('click')
    expect(password.attributes('type')).toBe('text')
    expect(wrapper.get('.password-toggle').attributes('aria-label')).toBe('隐藏密码')
  })
})
