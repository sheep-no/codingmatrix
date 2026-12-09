import { mount } from '@vue/test-utils'
import { afterEach, describe, expect, it } from 'vitest'

import MessageEditor from './MessageEditor.vue'

let wrapper

afterEach(() => {
  wrapper?.unmount()
  wrapper = null
})

function mountEditor() {
  wrapper = mount(MessageEditor, {
    props: { message: '原问题', visible: true },
    global: { stubs: { Teleport: true } }
  })
  return wrapper
}

describe('消息编辑框键盘操作', () => {
  it('Enter 保存，Shift + Enter 保留换行', async () => {
    const editor = mountEditor()
    const textarea = editor.get('.editor-textarea')
    await textarea.setValue('修改后的问题')

    await textarea.trigger('keydown', { key: 'Enter', shiftKey: true })
    expect(editor.emitted('save')).toBeUndefined()

    await textarea.trigger('keydown', { key: 'Enter' })
    expect(editor.emitted('save')).toEqual([['修改后的问题']])
  })

  it('Esc 取消并显示与主输入框一致的快捷键说明', async () => {
    const editor = mountEditor()

    expect(editor.get('.editor-hint').text()).toContain('Enter 保存')
    expect(editor.get('.editor-hint').text()).toContain('Shift + Enter 换行')

    await editor.get('.editor-textarea').trigger('keydown', { key: 'Escape' })
    expect(editor.emitted('cancel')).toHaveLength(1)
  })
})
