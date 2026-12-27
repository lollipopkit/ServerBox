/// The desk's preferences against a storage that fails, is slow, or tells of
/// this desk's own save: what is stored is only ever what the person chose.

import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { DeskPrefs, defaults } from '../desk/prefs.svelte'
import type { DeskPreferences } from '../desk/deskApi'
import { BrowserStorage, type DeskStorage } from '../desk/storage'

const STORED: DeskPreferences = {
  ...defaults(),
  accent: '#dc2626',
  dock: ['serverbox.files', 'acme.notes'],
  background_denied: ['acme.notes'],
}

/// The account's desk, kept as the agent keeps it.
class Agent implements DeskStorage {
  readonly #fallback = new BrowserStorage('prefs-test')
  stored: DeskPreferences = structuredClone(STORED)
  saves: DeskPreferences[] = []
  down = false
  /// Held open, each until called.
  loads: (() => void)[] | null = null
  slow: (() => void)[] | null = null
  wallpaperSha: string | null = null
  wallpaperLoads: ((url: string | null) => void)[] | null = null

  get remote() {
    return this.#fallback.remote
  }
  get keepsThemes() {
    return this.#fallback.keepsThemes
  }
  get events() {
    return this.#fallback.events
  }
  appItems = (app: string) => this.#fallback.appItems(app)
  appPut = (app: string, key: string, value: unknown) => this.#fallback.appPut(app, key, value)
  appRemove = (app: string, key: string) => this.#fallback.appRemove(app, key)
  setOnboarded = (done: boolean) => this.#fallback.setOnboarded(done)
  loadSession = (device: string) => this.#fallback.loadSession(device)
  saveSession = (device: string, expected: number, session: Parameters<DeskStorage['saveSession']>[2]) =>
    this.#fallback.saveSession(device, expected, session)
  putWallpaper = (_file: Blob) => this.#fallback.putWallpaper()
  deleteWallpaper = () => this.#fallback.deleteWallpaper()
  notifications = () => this.#fallback.notifications()
  markRead = (_read: Parameters<DeskStorage['markRead']>[0]) => this.#fallback.markRead()

  async load() {
    if (this.down) throw new Error('unreachable')
    const preferences = structuredClone(this.stored)
    if (this.loads) await new Promise<void>((resolve) => this.loads!.push(resolve))
    return { preferences, wallpaperSha: this.wallpaperSha, onboarded: true }
  }

  async wallpaperUrl() {
    if (this.wallpaperLoads) {
      return await new Promise<string | null>((resolve) => this.wallpaperLoads!.push(resolve))
    }
    return null
  }

  async savePreferences(p: DeskPreferences) {
    if (this.down) throw new Error('unreachable')
    if (this.slow) await new Promise<void>((resolve) => this.slow!.push(resolve))
    this.saves.push(p)
    this.stored = structuredClone(p)
  }
}

describe('desk preferences', () => {
  let agent: Agent
  let prefs: DeskPrefs

  beforeEach(() => {
    vi.useFakeTimers()
    agent = new Agent()
    prefs = new DeskPrefs(agent)
  })

  afterEach(() => {
    prefs.close()
    vi.useRealTimers()
  })

  it('never stores the defaults over a desk that could not be read', async () => {
    agent.down = true
    await prefs.load()
    expect(prefs.loaded).toBe(true)

    prefs.pin('acme.greeter')
    await vi.advanceTimersByTimeAsync(20_000)
    expect(agent.stored).toEqual(STORED)

    // Reachable again: what was done meanwhile is done to the stored desk.
    agent.down = false
    await vi.advanceTimersByTimeAsync(6_000)
    expect(agent.stored).toEqual({ ...STORED, dock: [...STORED.dock, 'acme.greeter'] })
    expect(prefs.value).toEqual(agent.stored)
  })

  it('keeps a change made while its own last save is being read back', async () => {
    await prefs.load()
    prefs.update({ accent: '#16a34a' })
    await vi.advanceTimersByTimeAsync(600)
    expect(agent.saves).toHaveLength(1)

    // The agent tells every tab of the save, this one too.
    agent.loads = []
    const echo = prefs.load()
    await vi.advanceTimersByTimeAsync(0)
    prefs.unpin('serverbox.files')
    agent.loads.shift()!()
    agent.loads = null
    await echo
    expect(prefs.value.dock).toEqual(['acme.notes'])

    await vi.advanceTimersByTimeAsync(600)
    expect(agent.stored).toEqual({ ...STORED, accent: '#16a34a', dock: ['acme.notes'] })
  })

  it('reads again when a save landed while it read', async () => {
    await prefs.load()
    agent.loads = []
    prefs.update({ accent: '#16a34a' })
    const before = prefs.load()
    await vi.advanceTimersByTimeAsync(600)
    expect(agent.saves).toHaveLength(1)
    agent.loads.shift()!()
    await vi.advanceTimersByTimeAsync(0)
    expect(agent.loads).toHaveLength(1)
    agent.loads.shift()!()
    agent.loads = null
    await before
    expect(prefs.value.accent).toBe('#16a34a')
  })

  it('stores what was changed behind a slow save when the desk closes', async () => {
    await prefs.load()
    agent.slow = []
    prefs.update({ accent: '#16a34a' })
    await vi.advanceTimersByTimeAsync(600)
    prefs.unpin('serverbox.files')
    await vi.advanceTimersByTimeAsync(600)
    expect(agent.slow).toHaveLength(1)
    prefs.close()

    agent.slow.shift()!()
    agent.slow = null
    await vi.advanceTimersByTimeAsync(0)
    expect(agent.stored).toEqual({ ...STORED, accent: '#16a34a', dock: ['acme.notes'] })
    expect(agent.saves).toHaveLength(2)
  })

  it('makes a change on what another browser stored', async () => {
    await prefs.load()
    prefs.setBackground('acme.greeter', false)
    prefs.addIcon({ kind: 'app', app_id: 'acme.greeter', label: '', col: null, row: null })
    agent.stored = { ...STORED, dock: ['serverbox.terminal'], background_denied: [] }
    await prefs.load()
    await vi.advanceTimersByTimeAsync(600)
    expect(agent.stored.dock).toEqual(['serverbox.terminal'])
    expect(agent.stored.background_denied).toEqual(['acme.greeter'])
    expect(agent.stored.icons.map((i) => i.app_id)).toEqual(['serverbox.files', 'serverbox.terminal', 'acme.greeter'])
  })

  it('retries a failed save after a transient error without requiring another edit', async () => {
    await prefs.load()
    agent.down = true
    prefs.update({ accent: '#16a34a' })
    await vi.advanceTimersByTimeAsync(600)
    expect(agent.saves).toHaveLength(0)

    agent.down = false
    await vi.advanceTimersByTimeAsync(5_500)
    expect(agent.saves).toHaveLength(1)
    expect(agent.stored.accent).toBe('#16a34a')
  })

  it('revokes a wallpaper object URL that resolves after close()', async () => {
    const revoke = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {})
    try {
      agent.wallpaperSha = 'sha-1'
      agent.wallpaperLoads = []
      // Not waited for: the desk starts without its picture.
      await prefs.load()
      expect(prefs.loaded).toBe(true)
      expect(agent.wallpaperLoads).toHaveLength(1)

      prefs.close()
      agent.wallpaperLoads.shift()!('blob:stale-wallpaper')
      await vi.advanceTimersByTimeAsync(0)

      expect(prefs.wallpaperUrl).toBeNull()
      expect(revoke).toHaveBeenCalledWith('blob:stale-wallpaper')
    } finally {
      revoke.mockRestore()
    }
  })

  it('drops an older concurrent load when a newer refresh finishes first', async () => {
    agent.loads = []
    const older = prefs.load()
    await vi.advanceTimersByTimeAsync(0)
    expect(agent.loads).toHaveLength(1)

    // Remote state changes and a newer load is triggered while the first is in flight.
    agent.stored = { ...STORED, accent: '#2563eb' }
    const newer = prefs.load()
    await vi.advanceTimersByTimeAsync(0)
    expect(agent.loads).toHaveLength(2)

    // Newer finishes first, then the stale older load resolves.
    agent.loads.pop()!()
    await newer
    expect(prefs.value.accent).toBe('#2563eb')

    agent.loads.shift()!()
    await older
    expect(prefs.value.accent).toBe('#2563eb')
  })
})
