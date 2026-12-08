import { mount } from '@vue/test-utils'
import { afterEach, describe, expect, it } from 'vitest'

import VersionHistoryModal from './VersionHistoryModal.vue'

afterEach(() => {
  document.body.innerHTML = ''
})

describe('VersionHistoryModal 版本历史', () => {
  it('renders local versions and emits restore index', async () => {
    const wrapper = mount(VersionHistoryModal, {
      props: {
        modelValue: true,
        file: { path: 'main.py', name: 'main.py' },
        fileVersions: {
          'main.py': [
            { label: 'v1', timestamp: '2026-12-06T10:00:00.000Z', source: 'generated', content: 'old' },
            { label: 'v2', timestamp: '2026-12-06T10:05:00.000Z', content: 'new' }
          ]
        },
        snapshots: []
      }
    })

    expect(document.body.textContent).toContain('v1')
    expect(document.body.textContent).toContain('v2')
    expect(document.body.textContent).toContain('生成时的初始版本')
    expect(document.body.textContent).not.toContain('暂无版本记录和快照')

    const restoreButtons = [...document.querySelectorAll('button')].filter(button => button.textContent.trim() === '恢复此版本')
    expect(restoreButtons).toHaveLength(2)
    restoreButtons[1].click()
    await wrapper.vm.$nextTick()
    expect(wrapper.emitted('restore')?.[0]).toEqual([1])

    wrapper.unmount()
  })
})
