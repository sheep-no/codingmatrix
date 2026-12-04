import { describe, expect, it, vi } from 'vitest'
import { createSkillsClient } from './skills'

describe('skills upload errors', () => {
  it('surfaces the backend detail instead of a bare status code', async () => {
    const body = {
      code: 'BAD_REQUEST',
      message: '名称无效：需以字母或汉字开头',
      details: { path: '/api/v1/skills/upload' },
    }
    const post = vi.fn().mockResolvedValue({
      ok: false,
      status: 400,
      json: async () => ({ detail: body.message }),
    })

    await expect(createSkillsClient({ post }).uploadSkill({ name: '1bad' }))
      .rejects.toThrow('名称无效：需以字母或汉字开头')
  })

  it('falls back to the status message when the body is empty', async () => {
    const post = vi.fn().mockResolvedValue({
      ok: false,
      status: 400,
      json: async () => { throw new SyntaxError('empty body') },
    })

    await expect(createSkillsClient({ post }).uploadSkill({ name: 'bad' }))
      .rejects.toThrow('上传 Skill 失败 (400)')
  })

  it('returns the skill payload on success', async () => {
    const created = { name: '巡检', category: 'other' }
    const post = vi.fn().mockResolvedValue({ ok: true, json: async () => created })

    await expect(createSkillsClient({ post }).uploadSkill({ name: '巡检' })).resolves.toEqual(created)
  })
})
