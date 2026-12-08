import { flushPromises, mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const { githubClient, githubStore, warning } = vi.hoisted(() => ({
  warning: vi.fn(),
  githubStore: {
    useGithub: false,
    githubUsername: '',
    setUseGithub: vi.fn(),
    setGithubUsername: vi.fn(),
    setGithubToken: vi.fn()
  },
  githubClient: {
    getGithubConfig: vi.fn(),
    setGithubConfig: vi.fn(),
    verifyGithub: vi.fn(),
    listRepos: vi.fn()
  }
}))

vi.mock('element-plus', () => ({
  ElMessage: { warning, success: vi.fn(), error: vi.fn() }
}))

vi.mock('@/stores/github', () => ({
  useGithubStore: () => githubStore
}))

vi.mock('@/utils/api/github', () => ({
  createGithubClient: () => githubClient
}))

import GithubConfigPanel from './GithubConfigPanel.vue'

describe('GithubConfigPanel', () => {
  beforeEach(() => {
    warning.mockReset()
    githubStore.setUseGithub.mockReset()
    githubClient.getGithubConfig.mockResolvedValue({ use_github: false, username: '', has_token: false })
  })

  it('reveals username and token inputs when enabling GitHub saving', async () => {
    const wrapper = mount(GithubConfigPanel)
    await flushPromises()
    expect(wrapper.find('.github-form').exists()).toBe(false)

    await wrapper.get('input[type="checkbox"]').setValue(true)
    await flushPromises()

    expect(wrapper.find('.github-form').exists()).toBe(true)
    expect(wrapper.find('#github-username').exists()).toBe(true)
    expect(wrapper.find('#github-token').exists()).toBe(true)
    expect(warning).not.toHaveBeenCalled()
    wrapper.unmount()
  })
})
