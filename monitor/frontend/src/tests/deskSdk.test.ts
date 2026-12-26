import { describe, expect, it, vi } from 'vitest'
import { connect } from '../../../sdk/serverbox-desk/src/index'
import { applyTheme } from '../../../sdk/serverbox-desk/src/ui'
import { bridgeApiError, BridgeError, WebAppBridge, type BackendHost } from '../desk/webapps/bridge.svelte'
import { ApiError } from '../lib/api'
import type { WindowHandle } from '../desk/sys/window.svelte'

/// The SDK in a frame and the desk's bridge, joined by a real port pair,
/// handed over the way the frame window would be.
function joined(permissions: string[], stylesheet: string | null = null, lost: string[] = []) {
  let reads = 0
  const backend: BackendHost = {
    call: async (fn, args) => {
      if (fn === 'refuse') throw new BridgeError('failedPrecondition', 'notScanned')
      return { fn, args }
    },
    job: async (fn) => ({ id: 1, function: fn, state: 'running', lines: [], next: 0 }),
    // Running, then done with the line it printed.
    view: async (since) => {
      if (reads === 1 && lost.length) throw new BridgeError(lost.shift()!)
      return ++reads < 2
        ? { id: 1, function: 'scan', state: 'running', lines: [], next: since }
        : { id: 1, function: 'scan', state: 'succeeded', lines: [{ seq: 0, text: 'found 3' }], next: 1, value: 3 }
    },
    cancel: async () => {},
    sudo: (_ask, run) => run({ password: 'pw', remember: false }),
  }
  const listeners: ((e: MessageEvent) => void)[] = []
  const parent = {}
  const handle = {
    id: 'w1',
    appId: 'acme_notes',
    appState: { page: 2 },
    lifecycle: 'active',
    setTitle: vi.fn(),
    notify: vi.fn(),
    open: vi.fn(() => 'w2'),
    storage: { get: vi.fn(async () => 'v'), set: vi.fn(), remove: vi.fn(), keys: vi.fn(async () => ['k']) },
  } as unknown as WindowHandle
  const bridge = new WebAppBridge({
    handle,
    allows: (p) => permissions.includes(p),
    theme: () => ({ dark: true, tokens: { '--color-accent': '#6750a4' } }),
    locale: () => 'de',
    stylesheet: () => stylesheet,
    backend,
  })
  const channel = { parent, self: { addEventListener: (_: 'message', f: (e: MessageEvent) => void) => listeners.push(f) } }
  const connecting = connect({ channel })
  const pair = new MessageChannel()
  bridge.attach(pair.port1)
  // From another window first: ignored.
  listeners.forEach((f) => f(new MessageEvent('message', { data: { sbm: 1, event: 'connect' }, source: null, ports: [new MessageChannel().port2] })))
  listeners.forEach((f) => f(new MessageEvent('message', { data: { sbm: 1, event: 'connect' }, source: parent as Window, ports: [pair.port2] })))
  return { bridge, handle, connecting }
}

describe('the desk SDK against the bridge', () => {
  it('connects, calls and hears events', async () => {
    const { bridge, handle, connecting } = joined(['notifications'])
    const desk = await connecting
    expect(desk.info).toMatchObject({ appId: 'acme_notes', appState: { page: 2 }, theme: { dark: true, tokens: { '--color-accent': '#6750a4' } }, locale: 'de', permissions: ['notifications'] })
    await desk.setTitle('Draft')
    expect(handle.setTitle).toHaveBeenCalledWith('Draft')
    expect(await desk.storage.get('k')).toBe('v')
    expect(await desk.call('sum', { a: 3 })).toEqual({ fn: 'sum', args: { a: 3 } })
    await expect(desk.call('refuse')).rejects.toMatchObject({ message: 'failedPrecondition', detail: 'notScanned' })
    const lines: string[] = []
    expect(await desk.job('scan', {}, { every: 1, onLine: (l) => lines.push(l), sudo: { title: 'Scan', body: 'As root' } })).toBe(3)
    expect(lines).toEqual(['found 3'])
    await desk.notify({ title: 'Saved' })
    expect(handle.notify).toHaveBeenCalled()

    const actions: string[] = []
    desk.on('action', ({ id }) => actions.push(id))
    bridge.action('refresh')
    await vi.waitFor(() => expect(actions).toEqual(['refresh']))
  })

  it('follows a job through lost requests, and to an answer about it', async () => {
    const through = await joined([], null, ['unreachable', 'signedOut', 'busy', 'unreachable']).connecting
    expect(await through.job('scan', {}, { every: 1 })).toBe(3)

    const refused = await joined([], null, ['unreachable', 'forbidden']).connecting
    await expect(refused.job('scan', {}, { every: 1 })).rejects.toThrow('forbidden')
  })

  it('caps exponential backoff, resets after recovery, and normalizes invalid every', async () => {
    const delays: number[] = []
    const realSetTimeout = globalThis.setTimeout
    const spy = vi.spyOn(globalThis, 'setTimeout').mockImplementation(((fn: (...args: unknown[]) => void, ms?: number) => {
      delays.push(ms ?? 0)
      return realSetTimeout(fn, 0)
    }) as typeof setTimeout)
    try {
      // Custom script: running -> 4x unanswered (5000, 10000, 15000, 15000) ->
      // running (recovers, resets wait to 5000) -> 1x unanswered (5000, proves reset!) -> succeeded.
      const listeners: ((e: MessageEvent) => void)[] = []
      const parent = {}
      const outcomes: Array<'running' | 'succeeded' | string> = [
        'running',
        'unreachable',
        'signedOut',
        'busy',
        'unreachable',
        'running',
        'unreachable',
        'succeeded',
      ]
      const backend: BackendHost = {
        call: async () => ({}),
        job: async (fn) => ({ id: 1, function: fn, state: 'running', lines: [], next: 0 }),
        view: async (since) => {
          const step = outcomes.shift()!
          if (step === 'running') return { id: 1, function: 'scan', state: 'running', lines: [], next: since }
          if (step === 'succeeded') return { id: 1, function: 'scan', state: 'succeeded', lines: [], next: since, value: 3 }
          throw new BridgeError(step)
        },
        cancel: async () => {},
        sudo: (_ask, run) => run({ password: 'pw', remember: false }),
      }
      const handle = {
        id: 'w-backoff',
        appId: 'acme_notes',
        appState: {},
        lifecycle: 'active',
        setTitle: vi.fn(),
        notify: vi.fn(),
        open: vi.fn(),
        storage: { get: vi.fn(), set: vi.fn(), remove: vi.fn(), keys: vi.fn() },
      } as unknown as WindowHandle
      const bridge = new WebAppBridge({
        handle,
        allows: () => true,
        theme: () => ({ dark: false, tokens: {} }),
        locale: () => 'en',
        stylesheet: () => null,
        backend,
      })
      const connecting = connect({
        channel: { parent, self: { addEventListener: (_: 'message', f: (e: MessageEvent) => void) => listeners.push(f) } },
      })
      const pair = new MessageChannel()
      bridge.attach(pair.port1)
      listeners.forEach((f) => f(new MessageEvent('message', { data: { sbm: 1, event: 'connect' }, source: parent as Window, ports: [pair.port2] })))
      const desk = await connecting
      expect(await desk.job('scan', {}, { every: 5000 })).toBe(3)
      // running(5000) -> 4 lost (5000, 10000, 15000, 15000) -> running(5000) -> lost after reset(5000)
      expect(delays).toEqual([5000, 5000, 10000, 15000, 15000, 5000, 5000])

      // Invalid every (0, negative, NaN) defaults to 1000ms; every > 15s keeps its own interval.
      for (const bad of [0, -5, Number.NaN]) {
        delays.length = 0
        const d = await joined([], null, ['unreachable']).connecting
        expect(await d.job('scan', {}, { every: bad })).toBe(3)
        expect(delays).toEqual([1000, 1000])
      }
      delays.length = 0
      const slow = await joined([], null, ['unreachable', 'unreachable']).connecting
      expect(await slow.job('scan', {}, { every: 20_000 })).toBe(3)
      expect(delays).toEqual([20_000, 20_000, 20_000])
    } finally {
      spy.mockRestore()
    }
  })

  it('rejects with notFound on the very first poll when another job replaced the started one', async () => {
    const listeners: ((e: MessageEvent) => void)[] = []
    const parent = {}
    const backend: BackendHost = {
      call: async () => ({}),
      job: async (fn) => ({ id: 7, function: fn, state: 'running', lines: [], next: 0 }),
      view: async () => ({ id: 8, function: 'other', state: 'running', lines: [], next: 0 }),
      cancel: async () => {},
      sudo: (_ask, run) => run({ password: 'pw', remember: false }),
    }
    const handle = {
      id: 'w2',
      appId: 'acme_notes',
      appState: {},
      lifecycle: 'active',
      setTitle: vi.fn(),
      notify: vi.fn(),
      open: vi.fn(),
      storage: { get: vi.fn(), set: vi.fn(), remove: vi.fn(), keys: vi.fn() },
    } as unknown as WindowHandle
    const bridge = new WebAppBridge({
      handle,
      allows: () => true,
      theme: () => ({ dark: false, tokens: {} }),
      locale: () => 'en',
      stylesheet: () => null,
      backend,
    })
    const connecting = connect({
      channel: { parent, self: { addEventListener: (_: 'message', f: (e: MessageEvent) => void) => listeners.push(f) } },
    })
    const pair = new MessageChannel()
    bridge.attach(pair.port1)
    listeners.forEach((f) => f(new MessageEvent('message', { data: { sbm: 1, event: 'connect' }, source: parent as Window, ports: [pair.port2] })))
    const desk = await connecting
    await expect(desk.job('scan', {}, { every: 1 })).rejects.toThrow('notFound')
  })

  it('maps proxy 502/503/504, 429, signedOut, and unavailable/busy while preserving backend codes and messages', () => {
    expect(bridgeApiError(new ApiError('signed out', 401, 'signedOut')).message).toBe('signedOut')
    expect(bridgeApiError(new ApiError('unreachable', undefined, 'unreachable')).message).toBe('unreachable')
    expect(bridgeApiError(new ApiError('HTTP 502', 502)).message).toBe('unreachable')
    expect(bridgeApiError(new ApiError('Bad Gateway', 502, undefined, { error: 'Bad Gateway' })).message).toBe('unreachable')
    expect(bridgeApiError(new ApiError('HTTP 503', 503)).message).toBe('unreachable')
    expect(bridgeApiError(new ApiError('HTTP 504', 504)).message).toBe('unreachable')
    // Explicit backend 503 code (e.g. appStopped, no message field) must not be masked as unreachable.
    expect(bridgeApiError(new ApiError('appStopped', 503, undefined, { error: 'appStopped' })).message).toBe('appStopped')
    expect(bridgeApiError(new ApiError('busy', 503, 'unavailable', { error: 'unavailable', message: 'busy' })).message).toBe('busy')
    expect(bridgeApiError(new ApiError('busy', 409, 'unavailable', { error: 'unavailable', message: 'busy' })).message).toBe('busy')
    expect(bridgeApiError(new ApiError('Too many requests', 429, undefined, { error: 'Too many requests' })).message).toBe('busy')
    expect(bridgeApiError(new ApiError('Rate limited', 429, 'rate_limited', { error: 'rate_limited', message: 'Too many requests' })).message).toBe('busy')
    expect(bridgeApiError(new ApiError('HTTP 429', 429)).message).toBe('busy')
    // WASM quota error on 429 stays explicit.
    expect(bridgeApiError(new ApiError('quota', 429, 'resourceExhausted', { error: 'resourceExhausted', message: 'quota' })).message).toBe('resourceExhausted')
    // ApiError.message fallback (e.g. clientTooOld reload instructions without body) is preserved.
    const old = bridgeApiError(new ApiError('Reload this tab to update', 426, 'client_too_old'))
    expect(old.message).toBe('client_too_old')
    expect(old.detail).toBe('Reload this tab to update')
    expect(bridgeApiError(new ApiError('denied', 403, 'forbidden', { error: 'forbidden', message: 'denied' })).message).toBe('forbidden')
  })

  it('throws the desk’s refusal', async () => {
    const { connecting } = joined([])
    const desk = await connecting
    await expect(desk.notify({ title: 'x' })).rejects.toThrow('notPermitted')
    await expect(desk.keepAlive('upload')).rejects.toThrow('notPermitted')
  })
})

describe('applyTheme', () => {
  it('draws an app the way the desk is, and lets go of a theme removed', () => {
    const root = document.createElement('div')
    applyTheme({ dark: true, tokens: { '--color-accent': '#6750a4', '--shape-card': '20px', color: 'red' } }, root)
    expect(document.documentElement.dataset.theme).toBe('dark')
    expect(root.classList.contains('lk')).toBe(true)
    expect(root.style.getPropertyValue('--color-accent')).toBe('#6750a4')
    // Only custom properties: a token cannot restyle the element itself.
    expect(root.style.color).toBe('')
    applyTheme({ dark: false, tokens: {} }, root)
    expect(document.documentElement.dataset.theme).toBe('light')
    expect(root.style.getPropertyValue('--color-accent')).toBe('')
    expect(root.style.getPropertyValue('--shape-card')).toBe('')
  })
})

describe('the desk’s design system in a frame', () => {
  it('loads the stylesheet the desk names and follows its theme', async () => {
    const { bridge, connecting } = joined([], '/desk-app/desk.css')
    // The SDK waits for the sheet; jsdom loads none, so it is told.
    let link: HTMLLinkElement | null = null
    await vi.waitFor(() => {
      link = document.head.querySelector('link[href="/desk-app/desk.css"]')
      expect(link).not.toBeNull()
    })
    expect(document.head.firstElementChild).toBe(link)
    link!.dispatchEvent(new Event('load'))
    await connecting
    expect(document.body.classList.contains('lk')).toBe(true)
    expect(document.documentElement.dataset.theme).toBe('dark')
    expect(document.body.style.getPropertyValue('--color-accent')).toBe('#6750a4')
    bridge.send('theme', { dark: false, tokens: {} })
    await vi.waitFor(() => expect(document.documentElement.dataset.theme).toBe('light'))
    expect(document.body.style.getPropertyValue('--color-accent')).toBe('')
    link!.remove()
  })
})
