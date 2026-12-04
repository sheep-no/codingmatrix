import { mount } from '@vue/test-utils'
import { afterEach, describe, expect, it } from 'vitest'

import LearningModal from './LearningModal.vue'

const baseProps = { modelValue: true }

afterEach(() => {
  document.body.innerHTML = ''
})

describe('LearningModal 学习统计展示', () => {
  it('shows weighted pattern stats and excludes test fixtures', () => {
    const wrapper = mount(LearningModal, {
      props: {
        ...baseProps,
        learningStats: {
          learned_patterns: 43,
          total_fixes_recorded: 136,
          total_sessions: 0,
          overall_success_rate: 0.63,
          success_rate_source: 'patterns',
          test_fixture_patterns: 3,
          test_fixture_fixes: 591,
          top_errors: [{ error_message: '未安装的包', frequency: 18, success_rate: 1 }]
        }
      }
    })
    const text = document.body.textContent

    expect(text).toContain('43')
    expect(text).toContain('136')
    expect(text).toContain('63%')
    expect(text).toContain('按历史修复模式的出现频次加权')
    expect(text).toContain('已排除 3 个测试夹具模式（591 次）')
    wrapper.unmount()
  })

  it('shows an empty state without misleading zero success rate', () => {
    const wrapper = mount(LearningModal, {
      props: {
        ...baseProps,
        learningStats: {
          learned_patterns: 0,
          total_fixes_recorded: 0,
          total_sessions: 0,
          overall_success_rate: 0,
          success_rate_source: 'none',
          test_fixture_patterns: 0,
          test_fixture_fixes: 0,
          top_errors: []
        }
      }
    })
    const text = document.body.textContent

    expect(text).toContain('暂无学习数据')
    expect(text).not.toContain('0%')
    wrapper.unmount()
  })
})
