import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const ask = vi.fn()
vi.mock('../lib/api', () => ({ getCapabilitiesFor: (...args: unknown[]) => ask(...args) }))
vi.mock('../lib/servers.svelte', () => ({ servers: { list: [{ id: 's', url: '', token: 't' }] } }))

const { capabilitiesStore } = await import('../lib/capabilities.svelte')

const refusal = (status?: number) => Object.assign(new Error('no'), { status })

describe('what an agent can do', () => {
  beforeEach(() => {
    vi.useFakeTimers()
    ask.mockReset()
    capabilitiesStore.clear('s')
  })
  afterEach(() => void vi.useRealTimers())

  it('is asked for until the agent has answered', async () => {
    ask.mockRejectedValueOnce(refusal()).mockRejectedValueOnce(refusal(502)).mockResolvedValue({ features: ['desk'] })
    const settled = capabilitiesStore.settle('s', new AbortController().signal)
    await vi.advanceTimersByTimeAsync(5000)
    await settled
    expect(ask).toHaveBeenCalledTimes(3)
    expect(capabilitiesStore.byServer.s?.features).toEqual(['desk'])
  })

  it('is not asked for again of an agent that has no such answer', async () => {
    ask.mockRejectedValue(refusal(404))
    await capabilitiesStore.settle('s', new AbortController().signal)
    expect(ask).toHaveBeenCalledTimes(1)
  })

  it('is given up with the desk', async () => {
    ask.mockRejectedValue(refusal())
    const gone = new AbortController()
    const settled = capabilitiesStore.settle('s', gone.signal)
    await vi.advanceTimersByTimeAsync(1500)
    gone.abort()
    await expect(settled).resolves.toBe(false)
    expect(ask).toHaveBeenCalledTimes(2)
  })

  it('stops without degrading when the session is unauthenticated (401)', async () => {
    ask.mockRejectedValue(refusal(401))
    await expect(capabilitiesStore.settle('s', new AbortController().signal)).resolves.toBe(false)
    expect(ask).toHaveBeenCalledTimes(1)
  })
})
