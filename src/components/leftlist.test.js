import { flushPromises, mount } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const apiMock = vi.hoisted(() => ({
  post: vi.fn(),
  delete: vi.fn(),
  deleteChatHistory: vi.fn(),
  logout: vi.fn()
}))

const userState = vi.hoisted(() => ({
  isLoggedIn: true,
  username: 'tester',
  isSuperUser: false,
  restoreUser: vi.fn(() => false),
  clearUser: vi.fn()
}))

const chatDbMock = vi.hoisted(() => ({
  deleteConversation: vi.fn()
}))

const routerMock = vi.hoisted(() => ({ push: vi.fn() }))

vi.mock('@/utils/api/index', () => ({ api: apiMock }))
vi.mock('@/utils/chatDatabase', () => ({ chatDB: chatDbMock }))
vi.mock('@/stores/user', () => ({
  useUserStore: () => userState
}))
vi.mock('vue-router', () => ({
  useRouter: () => routerMock
}))
vi.mock('element-plus', () => ({
  ElMessage: { error: vi.fn(), success: vi.fn() },
  ElMessageBox: { confirm: vi.fn() }
}))

import Leftlist from './leftlist.vue'
import { consumeLoginRedirect } from '@/utils/loginRedirect'

function jsonResponse(data, ok = true) {
  return {
    ok,
    status: ok ? 200 : 500,
    json: vi.fn().mockResolvedValue(data)
  }
}

function mountLeftlist() {
  return mount(Leftlist, {
    attachTo: document.body,
    global: {
      stubs: {
        ThemeSwitcher: true,
        LoginDialog: {
          props: ['visible'],
          template: '<div class="login-dialog" :data-visible="String(visible)"></div>'
        },
        VirtualHistoryList: {
          props: ['items', 'searchKeyword'],
          template: `<div class="virtual-history">
            <div v-for="item in items" :key="item.id" class="history-item">
              {{ item.title || item.prompt }}
              <button class="history-delete" @click="$emit('delete', item)">删除</button>
            </div>
          </div>`
        }
      }
    }
  })
}

async function openSearchBox(wrapper) {
  await wrapper.get('#toolkit').trigger('click')
  const item = wrapper.findAll('[role="menuitem"]').find(node => node.text().includes('搜索历史'))
  await item.trigger('click')
}

describe('搜索历史记录', () => {
  beforeEach(() => {
    vi.useFakeTimers()
    localStorage.clear()
    sessionStorage.clear()
    apiMock.post.mockReset()
    apiMock.delete.mockReset()
    apiMock.deleteChatHistory.mockReset()
    apiMock.deleteChatHistory.mockResolvedValue(jsonResponse({ ok: true }))
    apiMock.logout.mockReset()
    apiMock.logout.mockResolvedValue(true)
    chatDbMock.deleteConversation.mockReset()
    chatDbMock.deleteConversation.mockResolvedValue(true)
    routerMock.push.mockReset()
    userState.isLoggedIn = true
    userState.restoreUser.mockReturnValue(false)
    apiMock.post.mockResolvedValue(jsonResponse({ items: [], total: 0 }))
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  it('opens the search box from the toolkit', async () => {
    const wrapper = mountLeftlist()
    await openSearchBox(wrapper)

    expect(wrapper.get('.search-box').exists()).toBe(true)
    expect(wrapper.get('.search-input').attributes('placeholder')).toBe('搜索历史记录...')
    expect(wrapper.emitted('useTool')).toEqual([['searchHistory']])
    wrapper.unmount()
  })

  it('shows the history search box without opening the toolkit', () => {
    const wrapper = mountLeftlist()

    expect(wrapper.get('.search-box').exists()).toBe(true)
    expect(wrapper.get('.search-input').attributes('placeholder')).toBe('搜索历史记录...')
    expect(wrapper.get('.search-hint').text()).toContain('Enter 立即搜索')
    wrapper.unmount()
  })

  it('lists Nginx config in the toolkit menu', async () => {
    const wrapper = mountLeftlist()
    await wrapper.get('#toolkit').trigger('click')
    const labels = wrapper.findAll('[role="menuitem"]').map(node => node.text())
    expect(labels.some(text => text.includes('Nginx 配置'))).toBe(true)
    expect(labels.some(text => text.includes('Docker 配置'))).toBe(false)
    expect(labels.some(text => text.includes('临时工作流'))).toBe(false)
    expect(labels.some(text => text.includes('任务队列'))).toBe(false)
    wrapper.unmount()
  })

  it('groups toolkit entries into creation, operations and system sections', async () => {
    const wrapper = mountLeftlist()
    await wrapper.get('#toolkit').trigger('click')

    expect(wrapper.findAll('.toolkit-group-label').map(node => node.text())).toEqual([
      '创作',
      '运维',
      '系统'
    ])
    expect(wrapper.find('#toolkit-menu img').exists()).toBe(false)
    expect(wrapper.findAll('#toolkit-menu .tool-icon-svg').length).toBeGreaterThan(0)
    expect(wrapper.findAll('[role="menuitem"]').some(node => node.text().includes('Agent 项目'))).toBe(true)
    expect(wrapper.findAll('[role="menuitem"]').some(node => node.text().includes('虚拟角色'))).toBe(true)
    expect(wrapper.findAll('[role="menuitem"]').some(node => node.text().includes('虚拟姬'))).toBe(false)
    wrapper.unmount()
  })

  it('opens Nginx config from the toolkit', async () => {
    const wrapper = mountLeftlist()
    await wrapper.get('#toolkit').trigger('click')
    const entry = wrapper.findAll('[role="menuitem"]').find(node => node.text().includes('Nginx 配置'))
    await entry.trigger('click')
    expect(wrapper.emitted('useTool')).toEqual([['nginxConfig']])
    wrapper.unmount()
  })

  it('greys out toolkit entries for guests and prompts login on click', async () => {
    userState.isLoggedIn = false
    const wrapper = mountLeftlist()
    await wrapper.get('#toolkit').trigger('click')

    expect(wrapper.get('#toolkit-menu').classes()).toContain('is-guest')
    expect(wrapper.get('.toolkit-guest-hint').text()).toContain('登录')

    const entry = wrapper.findAll('[role="menuitem"]').find(node => node.text().includes('Nginx 配置'))
    await entry.trigger('click')

    expect(wrapper.emitted('useTool')).toBeUndefined()
    expect(wrapper.get('.login-dialog').attributes('data-visible')).toBe('true')
    wrapper.unmount()
  })

  it('prompts login instead of silently redirecting for guest workspace tools', async () => {
    userState.isLoggedIn = false
    const wrapper = mountLeftlist()
    await wrapper.get('#toolkit').trigger('click')

    const entry = wrapper.findAll('[role="menuitem"]').find(node => node.text().includes('PPT 生成'))
    await entry.trigger('click')

    expect(routerMock.push).not.toHaveBeenCalled()
    expect(wrapper.get('.login-dialog').attributes('data-visible')).toBe('true')
    expect(consumeLoginRedirect()).toBe('/ppt-generate')
    wrapper.unmount()
  })

  it('navigates in-page instead of opening a tab that leaves the home route behind', async () => {
    const openSpy = vi.spyOn(window, 'open')
    const wrapper = mountLeftlist()
    await wrapper.get('#toolkit').trigger('click')

    const entry = wrapper.findAll('[role="menuitem"]').find(node => node.text().includes('图表编辑器'))
    await entry.trigger('click')

    expect(openSpy).not.toHaveBeenCalled()
    expect(routerMock.push).toHaveBeenCalledWith('/chart-editor')
    openSpy.mockRestore()
    wrapper.unmount()
  })

  it('keeps workspace tool entries on the same tab', async () => {
    const openSpy = vi.spyOn(window, 'open')
    const wrapper = mountLeftlist()
    await wrapper.get('#toolkit').trigger('click')

    const entry = wrapper.findAll('[role="menuitem"]').find(node => node.text().includes('PPT 生成'))
    await entry.trigger('click')

    expect(openSpy).not.toHaveBeenCalled()
    expect(routerMock.push).toHaveBeenCalledWith('/ppt-generate')
    openSpy.mockRestore()
    wrapper.unmount()
  })

  it('posts prompt_keyword to /history and renders matches', async () => {
    apiMock.post.mockResolvedValue(jsonResponse({
      items: [{ id: 11, conversation_id: 3, title: '检索规划', prompt: '怎么做检索规划' }],
      total: 1
    }))
    const wrapper = mountLeftlist()
    await openSearchBox(wrapper)
    await wrapper.get('.search-input').setValue('检索')
    await wrapper.get('.search-btn').trigger('click')
    await vi.advanceTimersByTimeAsync(300)
    await flushPromises()

    expect(apiMock.post).toHaveBeenCalledWith('/history', {
      prompt_keyword: '检索',
      limit: 50,
      offset: 0
    })
    expect(wrapper.get('.history-item').text()).toContain('检索规划')
    wrapper.unmount()
  })

  it('searches while typing after the debounce delay', async () => {
    apiMock.post.mockResolvedValue(jsonResponse({
      items: [{ id: 15, conversation_id: 8, title: '输入即搜索', prompt: '输入即搜索' }],
      total: 1
    }))
    const wrapper = mountLeftlist()

    await wrapper.get('.search-input').setValue('输入')
    await vi.advanceTimersByTimeAsync(300)
    await flushPromises()

    expect(apiMock.post).toHaveBeenCalledWith('/history', {
      prompt_keyword: '输入',
      limit: 50,
      offset: 0
    })
    expect(wrapper.get('.history-item').text()).toContain('输入即搜索')
    wrapper.unmount()
  })

  it('shows a panel error and retries the failed search', async () => {
    apiMock.post
      .mockRejectedValueOnce(new Error('服务暂不可用'))
      .mockResolvedValueOnce(jsonResponse({
        items: [{ id: 12, conversation_id: 4, title: '联网搜索', prompt: '联网搜索' }],
        total: 1
      }))
    const wrapper = mountLeftlist()
    await openSearchBox(wrapper)
    await wrapper.get('.search-input').setValue('联网')
    await wrapper.get('.search-btn').trigger('click')
    await vi.advanceTimersByTimeAsync(300)
    await flushPromises()

    expect(wrapper.text()).toContain('服务暂不可用')
    await wrapper.get('.error-state button').trigger('click')
    await flushPromises()
    expect(apiMock.post).toHaveBeenCalledTimes(2)
    expect(wrapper.get('.history-item').text()).toContain('联网搜索')
    wrapper.unmount()
  })

  it('clears the keyword and reloads the full history list', async () => {
    apiMock.post
      .mockResolvedValueOnce(jsonResponse({
        items: [{ id: 13, conversation_id: 5, title: '匹配项', prompt: '匹配项' }],
        total: 1
      }))
      .mockResolvedValueOnce(jsonResponse({
        items: [
          { id: 13, conversation_id: 5, title: '匹配项', prompt: '匹配项' },
          { id: 14, conversation_id: 6, title: '全部会话', prompt: '全部会话' }
        ],
        total: 2
      }))
    const wrapper = mountLeftlist()
    await openSearchBox(wrapper)
    await wrapper.get('.search-input').setValue('匹配')
    await wrapper.get('.search-btn').trigger('click')
    await vi.advanceTimersByTimeAsync(300)
    await flushPromises()

    await wrapper.get('.clear-btn').trigger('click')
    await flushPromises()
    expect(wrapper.get('.search-input').element.value).toBe('')
    expect(apiMock.post).toHaveBeenLastCalledWith('/history', {
      prompt_keyword: '',
      limit: 50,
      offset: 0
    })
    expect(wrapper.findAll('.history-item')).toHaveLength(2)
    wrapper.unmount()
  })

  it('删除会话时通过导出的 chatDB 单例清理 IndexedDB（FRESCAN-59）', async () => {
    apiMock.post.mockResolvedValue(jsonResponse({
      items: [{ id: 21, conversation_id: 7, title: '待删除会话', prompt: '待删除会话' }],
      total: 1
    }))
    const wrapper = mountLeftlist()
    await openSearchBox(wrapper)
    await wrapper.get('.search-input').setValue('待删除')
    await wrapper.get('.search-btn').trigger('click')
    await vi.advanceTimersByTimeAsync(300)
    await flushPromises()

    await wrapper.get('.history-delete').trigger('click')
    await flushPromises()

    expect(apiMock.deleteChatHistory).toHaveBeenCalledWith([7])
    expect(chatDbMock.deleteConversation).toHaveBeenCalledWith(7)
    expect(wrapper.findAll('.history-item')).toHaveLength(0)
    wrapper.unmount()
  })

  it('侧边栏退出时通知服务端吊销令牌并清理本地登录态', async () => {
    const wrapper = mountLeftlist()
    await flushAfterLogout(wrapper)

    expect(apiMock.logout).toHaveBeenCalledTimes(1)
    expect(userState.clearUser).toHaveBeenCalled()
    expect(wrapper.emitted('logout')).toHaveLength(1)
    wrapper.unmount()
  })
})

async function flushAfterLogout(wrapper) {
  await wrapper.get('.logout-btn').trigger('click')
  await flushPromises()
}
