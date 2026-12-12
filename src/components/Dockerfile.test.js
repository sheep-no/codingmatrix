import { mount } from '@vue/test-utils'
import { describe, expect, it } from 'vitest'

import Dockerfile from './Dockerfile.vue'

describe('Dockerfile config modal', () => {
  it('shows the add-service action and full service names', () => {
    const wrapper = mount(Dockerfile, { props: { visible: true } })
    expect(wrapper.get('.add-service-btn').text()).toContain('添加服务')
    expect(wrapper.findAll('.service-name').map((node) => node.text())).toEqual([
      '前端应用',
      '后端 API',
      'MySQL 数据库',
    ])
    expect(wrapper.findAll('.service-name').map((node) => node.attributes('title'))).toEqual([
      '前端应用',
      '后端 API',
      'MySQL 数据库',
    ])
  })

  it('generates compose service keys that are valid YAML identifiers', () => {
    const wrapper = mount(Dockerfile, { props: { visible: true } })
    const compose = wrapper.get('.config-content').text()
    expect(compose).toContain('  frontend:')
    expect(compose).toContain('  api:')
    expect(compose).toContain('  mysql:')
    expect(compose).not.toContain('前端应用:')
    expect(compose).not.toContain('后端 API:')
  })

  it('validates the generated compose config locally', async () => {
    const wrapper = mount(Dockerfile, { props: { visible: true } })
    const validateButton = wrapper.findAll('.action-btn').find(node => node.text().includes('本地验证'))
    await validateButton.trigger('click')
    expect(wrapper.get('.validation-message').text()).toContain('验证通过')

    const state = wrapper.vm.$.setupState
    const services = state.services?.value ?? state.services
    services[0].image = ''
    await validateButton.trigger('click')
    expect(wrapper.get('.validation-message').text()).toContain('缺少镜像')
  })
})
