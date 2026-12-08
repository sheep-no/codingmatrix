import { mount } from '@vue/test-utils'
import { describe, expect, it } from 'vitest'
import AgentWorkspace from './AgentWorkspace.vue'

const baseProps = {
  stages: [],
  overallProgress: 0,
  decisions: [],
  decisionAnswers: {},
  executionSteps: [{ category: 'write', description: '写入文件', timestamp: Date.now() }],
  logs: [{ level: 'info', message: '日志内容', timestamp: Date.now() }]
}

describe('AgentWorkspace merged section accessibility', () => {
  it('exposes keyboard toggles for execution steps and logs', async () => {
    const wrapper = mount(AgentWorkspace, { props: baseProps })

    const headers = wrapper.findAll('.merged-section-header')
    expect(headers).toHaveLength(2)

    const steps = headers[0]
    expect(steps.attributes('role')).toBe('button')
    expect(steps.attributes('tabindex')).toBe('0')
    expect(steps.attributes('aria-expanded')).toBe('false')
    expect(steps.attributes('aria-label')).toBe('展开或收起执行步骤')

    await steps.trigger('keydown', { key: 'Enter' })
    expect(steps.attributes('aria-expanded')).toBe('true')
    expect(wrapper.find('.steps-list-merged').exists()).toBe(true)

    await steps.trigger('keydown', { key: ' ' })
    expect(steps.attributes('aria-expanded')).toBe('false')

    const logs = headers[1]
    await logs.trigger('keydown', { key: ' ' })
    expect(logs.attributes('aria-expanded')).toBe('true')
    expect(wrapper.find('.logs-container-merged').exists()).toBe(true)
  })
})

describe('AgentWorkspace validation results', () => {
  const mountWithValidation = (validationResults) => mount(AgentWorkspace, {
    props: {
      ...baseProps,
      validationResults
    }
  })

  it('marks static-only validation as not fully passed', () => {
    const wrapper = mountWithValidation({
      passed: true,
      runtimeVerified: false,
      checks: [{ name: '语法检查', passed: true, message: '' }],
      issues: []
    })

    const status = wrapper.find('.validation-status')
    expect(status.classes()).toContain('partial')
    expect(status.text()).toContain('静态校验通过')
    expect(status.text()).toContain('测试未运行')
    expect(status.text()).not.toContain('全部通过')
  })

  it('renders skipped checks with a neutral state', () => {
    const wrapper = mountWithValidation({
      passed: true,
      runtimeVerified: false,
      checks: [{ name: '运行时与自动化测试', passed: false, status: 'skipped', message: '未执行测试' }],
      issues: []
    })

    const check = wrapper.find('.check-item')
    expect(check.classes()).toContain('check-skipped')
    expect(check.find('.check-icon').text()).toBe('–')
  })

  it('keeps the all-passed label when runtime verification ran', () => {
    const wrapper = mountWithValidation({
      passed: true,
      runtimeVerified: true,
      checks: [{ name: '语法检查', passed: true }],
      issues: []
    })

    expect(wrapper.find('.validation-status').text()).toBe('全部通过')
  })

  it('treats static-only success with passed=false as partial', () => {
    const wrapper = mountWithValidation({
      passed: false,
      staticPassed: true,
      status: 'partial',
      runtimeVerified: false,
      checks: [
        { name: '语法检查', passed: true },
        { name: '运行时与自动化测试', passed: false, status: 'skipped' }
      ],
      issues: []
    })

    const status = wrapper.find('.validation-status')
    expect(status.classes()).toContain('partial')
    expect(status.text()).toBe('静态校验通过 · 测试未运行')
  })
})

describe('AgentWorkspace 项目进度', () => {
  const mountWorkspace = (stages, overallProgress) => mount(AgentWorkspace, {
    props: {
      ...baseProps,
      stages,
      overallProgress
    }
  })

  it('does not show 100% before every stage completes', () => {
    const wrapper = mountWorkspace([
      { id: '1', name: '需求分析', status: 'completed' },
      { id: '2', name: '项目验证', status: 'running', progress: 80 }
    ], 100)

    expect(wrapper.get('.progress-label').text()).toContain('1 / 2 个阶段完成')
    expect(wrapper.get('.progress-value').text()).toBe('99%')
    expect(wrapper.get('.progress-track').attributes('aria-valuenow')).toBe('99')
    wrapper.unmount()
  })

  it('shows a single completed state when all stages finish', () => {
    const wrapper = mountWorkspace([
      { id: '1', name: '需求分析', status: 'completed' },
      { id: '2', name: '项目验证', status: 'completed' }
    ], 100)

    expect(wrapper.get('.progress-label').text()).toContain('已完成 · 共 2 个阶段')
    expect(wrapper.get('.progress-value').text()).toBe('已完成')
    expect(wrapper.get('.progress-value').text()).not.toContain('100%')
    wrapper.unmount()
  })
})
