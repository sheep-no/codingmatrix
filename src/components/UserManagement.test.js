import { flushPromises, mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const { getUsers, deleteUser } = vi.hoisted(() => ({
  getUsers: vi.fn(),
  deleteUser: vi.fn()
}))

vi.mock('element-plus', () => ({
  ElMessage: { success: vi.fn(), error: vi.fn() }
}))

vi.mock('@/utils/api/index', () => ({
  api: {
    getUsers,
    createUser: vi.fn(),
    updateUser: vi.fn(),
    resetUserPassword: vi.fn(),
    deleteUser
  }
}))

vi.mock('@/stores/user', () => ({
  useUserStore: () => ({ userId: 1 })
}))

import { ElMessage } from 'element-plus'
import UserManagement from './UserManagement.vue'

describe('UserManagement 弹窗可访问性（FRESCAN-63）', () => {
  beforeEach(() => {
    getUsers.mockReset()
    getUsers.mockResolvedValue({ users: [], total: 0, page: 1, page_size: 10 })
    deleteUser.mockReset()
    vi.mocked(ElMessage.success).mockClear()
  })

  it('创建用户弹窗暴露 dialog 语义并支持 Escape 关闭', async () => {
    const wrapper = mount(UserManagement, { attachTo: document.body })
    await flushPromises()

    await wrapper.get('button.create-user-btn').trigger('click')

    const dialog = wrapper.get('[role="dialog"]')
    expect(dialog.attributes('aria-modal')).toBe('true')
    expect(dialog.attributes('aria-labelledby')).toBe('create-user-dialog-title')
    expect(wrapper.get('#create-user-dialog-title').text()).toBe('创建用户')

    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }))
    await flushPromises()

    expect(wrapper.find('[role="dialog"]').exists()).toBe(false)
    wrapper.unmount()
  })

  it('删除成功后关闭确认框并提示成功', async () => {
    getUsers.mockResolvedValue({
      users: [
        {
          id: 5,
          username: 'qa_delete',
          email: 'qa_delete@example.com',
          permission_level: 'normal',
          created_at: '2026-12-04T10:00:00Z'
        }
      ],
      total: 1,
      page: 1,
      page_size: 10
    })
    deleteUser.mockResolvedValue(true)

    const wrapper = mount(UserManagement, { attachTo: document.body })
    await flushPromises()

    await wrapper.get('.user-card .action-btn.delete').trigger('click')
    await flushPromises()
    await wrapper.get('.modal-footer .btn-danger').trigger('click')
    await flushPromises()

    expect(deleteUser).toHaveBeenCalledWith(5)
    expect(ElMessage.success).toHaveBeenCalledWith('用户已删除')
    expect(wrapper.find('[aria-labelledby="delete-confirm-dialog-title"]').exists()).toBe(false)
    expect(getUsers).toHaveBeenCalledTimes(2)
    wrapper.unmount()
  })
})
