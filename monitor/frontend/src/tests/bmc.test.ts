import { get } from 'svelte/store'
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { render, screen, fireEvent, waitFor } from '@testing-library/svelte'
import '@testing-library/jest-dom/vitest'
import Bmc from '../desk/apps/bmc/BmcApp.svelte'
import { LL } from '../i18n/i18n-svelte'
import { api, ApiError } from '../lib/api'
import { bmcErrorText, keepPasswords, prettyFingerprint } from '../lib/bmc'
import bmcApp from '../desk/apps/bmc/manifest'
import type { BmcStatus, BmcTarget, Capabilities } from '../types'

vi.mock('../lib/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../lib/api')>()),
  api: { getBmc: vi.fn(), updateBmc: vi.fn(), probeBmc: vi.fn(), bmcStatus: vi.fn(), bmcPower: vi.fn() },
}))
const ll = get(LL)
const getBmc = vi.mocked(api.getBmc)
const updateBmc = vi.mocked(api.updateBmc)
const bmcStatus = vi.mocked(api.bmcStatus)
const bmcPower = vi.mocked(api.bmcPower)

const rack: BmcTarget = {
  id: 't1',
  name: 'rack-1',
  url: 'https://10.0.0.9',
  username: 'admin',
  has_password: true,
  cert_sha256: 'ab'.repeat(32),
}

const status: BmcStatus = {
  snapshot: {
    topology: {
      root: { product: null, vendor: null, version: '1.6.0' },
      system: {
        power_state: 'on',
        model: 'R740',
        manufacturer: 'Dell',
        serial: 'S1',
        bios_version: '2.1',
        health: 'OK',
      },
      has_multiple_systems: false,
    },
    sensors: { temperatures: [{ name: 'Inlet', value: 21, unit: '°C' }], fans: [], watts: 180 },
    sensors_truncated: false,
  },
  intents: ['gracefulShutdown', 'forceOff'],
}

describe('the BMC helpers', () => {
  it('offers the page on an agent that serves it, over a link the account may act on', () => {
    const caps = (features: string[], ok: boolean) => ({ features, access: { ok } }) as unknown as Capabilities
    expect(bmcApp.available(caps(['bmc'], true))).toBe(true)
    expect(bmcApp.available(caps(['bmc'], false))).toBe(false)
  })

  it('phrases the BMC failure the agent passes on, not its 502', () => {
    const e = new ApiError('bmc', 502, undefined, { error: 'bmc', failure: 'unauthorized', detail: null })
    expect(bmcErrorText(e)).toBe(ll.bmcUnauthorized())
    const odd = new ApiError('bmc', 502, undefined, { error: 'bmc', failure: 'somethingNew', detail: 'x' })
    expect(bmcErrorText(odd)).toBe('somethingNew: x')
    const lost = new ApiError('passwordRequired', 409, undefined, { error: 'passwordRequired' })
    expect(bmcErrorText(lost)).toContain(ll.bmcPasswordRequired())
    const moved = new ApiError('passwordRequired', 400, undefined, { error: 'passwordRequired', index: 0 })
    expect(bmcErrorText(moved)).toContain(ll.bmcPasswordAgain())
  })

  it('keeps every stored password on a write and shows a fingerprint as a console does', () => {
    expect(keepPasswords([rack])[0]).toEqual({
      id: 't1',
      name: 'rack-1',
      url: 'https://10.0.0.9',
      username: 'admin',
      password: null,
      cert_sha256: rack.cert_sha256,
    })
    expect(prettyFingerprint('abcd12')).toBe('AB:CD:12')
  })
})

describe('the BMC page', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    getBmc.mockResolvedValue({ targets: [rack] })
    bmcStatus.mockResolvedValue(status)
  })
  afterEach(() => vi.useRealTimers())

  it('shows the selected target’s state and offers only the actions it answers', async () => {
    render(Bmc)
    expect(await screen.findByText('R740')).toBeInTheDocument()
    expect(screen.getByText(ll.bmcStateOn())).toBeInTheDocument()
    expect(screen.getByText('180 W')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: ll.bmcIntentForceOff() })).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: ll.bmcIntentPowerCycle() })).not.toBeInTheDocument()
  })

  it('asks before a power action and then sends it', async () => {
    bmcPower.mockResolvedValue({ outcome: { kind: 'done' } })
    render(Bmc)
    await fireEvent.click(await screen.findByRole('button', { name: ll.bmcIntentForceOff() }))
    expect(bmcPower).not.toHaveBeenCalled()
    const buttons = screen.getAllByRole('button', { name: ll.bmcIntentForceOff() })
    await fireEvent.click(buttons[buttons.length - 1])
    await waitFor(() => expect(bmcPower).toHaveBeenCalledWith('t1', 'forceOff'))
  })

  it('reads the target selected while another is still being asked', async () => {
    getBmc.mockResolvedValue({ targets: [rack, { ...rack, id: 't2', name: 'rack-2' }] })
    // rack-1 never answers.
    let first: AbortSignal | undefined
    bmcStatus.mockImplementation((id, signal) => {
      if (id === 't2') return Promise.resolve(status)
      first = signal
      return new Promise(() => {})
    })
    render(Bmc)
    await fireEvent.click(await screen.findByText('rack-2'))
    expect(await screen.findByText('R740')).toBeInTheDocument()
    expect(first?.aborted).toBe(true)
  })

  it('reads again after a power action, past a read asked before it', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    bmcPower.mockResolvedValue({ outcome: { kind: 'done' } })
    render(Bmc)
    await screen.findByText('R740')
    // The next poll hangs.
    bmcStatus.mockImplementation(() => new Promise(() => {}))
    await vi.advanceTimersByTimeAsync(30_000)
    const asked = bmcStatus.mock.calls.length
    await fireEvent.click(screen.getByRole('button', { name: ll.bmcIntentForceOff() }))
    const buttons = screen.getAllByRole('button', { name: ll.bmcIntentForceOff() })
    await fireEvent.click(buttons[buttons.length - 1])
    await vi.advanceTimersByTimeAsync(5_000)
    expect(bmcStatus.mock.calls.length).toBe(asked + 1)
  })

  it('adds a target, to none as well', async () => {
    getBmc.mockResolvedValue({ targets: [] })
    render(Bmc)
    expect(await screen.findByText(ll.bmcEmptyState())).toBeInTheDocument()
    await fireEvent.click(screen.getByRole('button', { name: ll.bmcAdd() }))
    expect(await screen.findByRole('dialog')).toBeInTheDocument()
  })

  it('does not send a refused password again until asked to', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    bmcStatus.mockRejectedValue(new ApiError('bmc', 502, undefined, { error: 'bmc', failure: 'unauthorized' }))
    render(Bmc)
    expect(await screen.findByText(ll.bmcUnauthorized())).toBeInTheDocument()
    await vi.advanceTimersByTimeAsync(120_000)
    expect(bmcStatus).toHaveBeenCalledTimes(1)

    // One that is only out of reach is asked again.
    bmcStatus.mockRejectedValue(new ApiError('bmc', 502, undefined, { error: 'bmc', failure: 'unreachable' }))
    const refresh = screen.getAllByRole('button', { name: ll.refresh() })
    await fireEvent.click(refresh[refresh.length - 1])
    await vi.advanceTimersByTimeAsync(60_000)
    expect(bmcStatus).toHaveBeenCalledTimes(4)
  })

  it('removes a target by sending the set without it, passwords kept', async () => {
    updateBmc.mockResolvedValue({ targets: [] })
    render(Bmc)
    await screen.findByText('R740')
    await fireEvent.click(screen.getByRole('button', { name: ll.bmcRemove() }))
    const confirm = screen.getAllByRole('button', { name: ll.bmcRemove() })
    await fireEvent.click(confirm[confirm.length - 1])
    await waitFor(() => expect(updateBmc).toHaveBeenCalledWith([], undefined, expect.anything()))
  })
})
