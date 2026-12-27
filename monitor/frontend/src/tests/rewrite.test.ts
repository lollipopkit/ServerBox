import { describe, expect, it, vi } from 'vitest'
import { ApiError, errorFromBody } from '../lib/api'
import { changedElsewhere, madeFrom, rewrite } from '../lib/rewrite'

const refused = () => errorFromBody(409, { error: 'changed_elsewhere' })

describe('saving a list the agent keeps whole', () => {
  it('names the list it was made from, to an agent that names them', () => {
    expect(madeFrom('ab')).toBe('?revision=ab')
    expect(madeFrom(undefined)).toBe('')
  })

  it('makes the change again in what is there now, once', async () => {
    const read = vi.fn(async () => ['theirs'])
    const write = vi.fn(async (now: string[]) => [...now, 'mine'])
    expect(await rewrite(['held'], read, write)).toEqual(['held', 'mine'])
    expect(read).not.toHaveBeenCalled()

    write.mockRejectedValueOnce(refused())
    expect(await rewrite(['held'], read, write)).toEqual(['theirs', 'mine'])

    write.mockRejectedValueOnce(refused()).mockRejectedValueOnce(refused())
    await expect(rewrite(['held'], read, write)).rejects.toSatisfy(changedElsewhere)
  })

  it('leaves every other refusal to the caller', async () => {
    const read = vi.fn(async () => 1)
    const other = new ApiError('duplicateName', 400)
    await expect(rewrite(0, read, () => Promise.reject(other))).rejects.toBe(other)
    expect(read).not.toHaveBeenCalled()
  })
})
