/// One desk's preferences: accent, wallpaper, dock, icons. Loaded once, saved
/// after a pause, and taken again when another tab changed them.

import { defaultDock } from './registry.svelte'
import type { DeskIcon, DeskPreferences } from './deskApi'
import type { DeskStorage } from './storage'

export const WALLPAPERS = ['bloom', 'dusk', 'nightfall', 'graphite'] as const
export type WallpaperPreset = (typeof WALLPAPERS)[number]

/// The first is the default (stored as `null`): ClawBox's berry.
export const ACCENTS = ['#8b2252', '#2563eb', '#7c3aed', '#dc2626', '#ea580c', '#ca8a04', '#16a34a', '#0891b2', '#525252']

export function defaults(): DeskPreferences {
  return {
    accent: null,
    wallpaper: 'preset:bloom',
    wallpaper_fit: 'cover',
    dock: defaultDock(),
    icons: [
      { id: 'files', kind: 'app', app_id: 'serverbox.files', label: '', col: null, row: null },
      { id: 'terminal', kind: 'app', app_id: 'serverbox.terminal', label: '', col: null, row: null },
    ],
    background: true,
    background_denied: [],
  }
}

const SAVE_DELAY_MS = 500
/// Until what is stored is asked for again, when it could not be read.
const RETRY_MS = 5000

/// A change to the preferences, made from what they are at the time.
type Change = (now: DeskPreferences) => Partial<DeskPreferences>

export class DeskPrefs {
  value = $state<DeskPreferences>(defaults())
  /// The custom wallpaper as an object URL, while there is one.
  wallpaperUrl = $state<string | null>(null)
  /// The stored preferences have been read (the defaults stand until then).
  loaded = $state(false)
  /// The account is done with the first-run guide (`/desk/onboarding`).
  onboarded = $state(true)
  #wallpaperSha: string | null = null
  #storage: DeskStorage
  #timer: ReturnType<typeof setTimeout> | null = null
  /// What is stored has been read. Until then nothing is: it would replace the
  /// account's desk with the defaults.
  #read = false
  /// Changes made here and not known to be stored, made again over whatever is
  /// read meanwhile.
  #unsaved: Change[] = []
  #saves = 0
  #saving: Promise<void> = Promise.resolve()
  #loadSeq = 0
  #wallpaperSeq = 0
  #closed = false

  constructor(storage: DeskStorage) {
    this.#storage = storage
  }

  get remote(): boolean {
    return this.#storage.remote
  }

  /// The first-run guide is shown until the account is done with it.
  get needsGuide(): boolean {
    return this.loaded && !this.onboarded
  }

  /// Lets [appId] run while hidden, or not.
  setBackground(appId: string, allowed: boolean) {
    this.update((now) => {
      const others = now.background_denied.filter((id) => id !== appId)
      return { background_denied: allowed ? others : [...others, appId] }
    })
  }

  /// The preset id, or null for the custom image.
  get preset(): WallpaperPreset | null {
    const id = this.value.wallpaper.startsWith('preset:') ? this.value.wallpaper.slice(7) : null
    return id && (WALLPAPERS as readonly string[]).includes(id) ? (id as WallpaperPreset) : null
  }

  async load() {
    if (this.#closed) return
    const seq = ++this.#loadSeq
    try {
      let saves: number
      let stored: Awaited<ReturnType<DeskStorage['load']>>
      do {
        saves = this.#saves
        stored = await this.#storage.load()
        if (this.#closed || seq !== this.#loadSeq) return
        // Read before a save that has landed since: not what is stored now.
      } while (saves !== this.#saves)
      const { preferences, wallpaperSha, onboarded } = stored
      this.#read = true
      this.onboarded = onboarded
      // A preference newer than what was stored takes its default.
      this.value = this.#unsaved.reduce<DeskPreferences>((now, change) => ({ ...now, ...change(now) }), { ...defaults(), ...preferences })
      // Beside the rest: the desk does not wait for a picture.
      if (wallpaperSha !== this.#wallpaperSha) void this.#readWallpaper(wallpaperSha, seq)
    } catch {
      // What is shown stands: the defaults, or what was read last.
    }
    if (!this.#closed && seq === this.#loadSeq) this.loaded = true
  }

  async #readWallpaper(sha: string | null, seq: number) {
    const wpSeq = ++this.#wallpaperSeq
    let url: string | null
    try {
      url = sha ? await this.#storage.wallpaperUrl() : null
    } catch {
      // The next load asks again.
      return
    }
    if (this.#closed || seq !== this.#loadSeq || wpSeq !== this.#wallpaperSeq) {
      if (url) URL.revokeObjectURL(url)
      return
    }
    this.#setWallpaperUrl(url)
    this.#wallpaperSha = sha
  }

  /// [patch] as a function where it is made from what the preferences are.
  update(patch: Partial<DeskPreferences> | Change) {
    if (this.#closed) return
    const change = typeof patch === 'function' ? patch : () => patch
    this.#unsaved.push(change)
    this.value = { ...this.value, ...change(this.value) }
    this.#saveIn(SAVE_DELAY_MS)
  }

  #saveIn(ms: number) {
    if (this.#closed) return
    if (this.#timer) clearTimeout(this.#timer)
    this.#timer = setTimeout(() => {
      this.#timer = null
      // One at a time: an earlier one must not land last.
      this.#saving = this.#saving.then(() => this.#save())
    }, ms)
  }

  async #save() {
    if (!this.#read) await this.load()
    if (this.#closed) return
    if (!this.#read) {
      if (!this.#timer) this.#saveIn(RETRY_MS)
      return
    }
    if (this.#unsaved.length === 0) return
    const sent = [...this.#unsaved]
    try {
      await this.#storage.savePreferences($state.snapshot(this.value) as DeskPreferences)
      this.#saves++
      this.#unsaved = this.#unsaved.filter((change) => !sent.includes(change))
    } catch {
      if (!this.#closed && !this.#timer && this.#unsaved.length > 0) {
        this.#saveIn(RETRY_MS)
      }
    }
  }

  /// The guide is done with, whether it was walked through or skipped.
  markOnboarded() {
    this.#setOnboarded(true)
  }

  /// Offers it again (Settings).
  showGuideAgain() {
    this.#setOnboarded(false)
  }

  #setOnboarded(done: boolean) {
    this.onboarded = done
    // Unsaved, it is shown (or not) again on the next load.
    void this.#storage.setOnboarded(done).catch(() => {})
  }

  pin(appId: string) {
    if (this.value.dock.includes(appId)) return
    this.update((now) => (now.dock.includes(appId) ? {} : { dock: [...now.dock, appId] }))
  }

  unpin(appId: string) {
    this.update((now) => ({ dock: now.dock.filter((id) => id !== appId) }))
  }

  moveInDock(appId: string, to: number) {
    this.update((now) => {
      const dock = now.dock.filter((id) => id !== appId)
      dock.splice(Math.max(0, Math.min(to, dock.length)), 0, appId)
      return { dock }
    })
  }

  addIcon(icon: Omit<DeskIcon, 'id'>) {
    const id = typeof crypto.randomUUID === 'function' ? crypto.randomUUID() : `i${Date.now().toString(36)}`
    this.update((now) => (now.icons.some((i) => i.id === id) ? {} : { icons: [...now.icons, { ...icon, id }] }))
  }

  removeIcon(id: string) {
    this.update((now) => ({ icons: now.icons.filter((i) => i.id !== id) }))
  }

  renameIcon(id: string, label: string) {
    this.update((now) => ({ icons: now.icons.map((i) => (i.id === id ? { ...i, label } : i)) }))
  }

  placeIcon(id: string, col: number, row: number) {
    this.update((now) => {
      // A cell holds one icon: whoever was there swaps into the moved one's.
      const moved = now.icons.find((i) => i.id === id)
      if (!moved) return {}
      return {
        icons: now.icons.map((i) => {
          if (i.id === id) return { ...i, col, row }
          if (i.col === col && i.row === row) return { ...i, col: moved.col ?? null, row: moved.row ?? null }
          return i
        }),
      }
    })
  }

  async setCustomWallpaper(file: Blob) {
    await this.#storage.putWallpaper(file)
    this.#wallpaperSha = null
    this.update({ wallpaper: 'custom' })
    await this.load()
  }

  async removeCustomWallpaper() {
    this.#wallpaperSeq++
    await this.#storage.deleteWallpaper()
    this.#wallpaperSeq++
    this.#setWallpaperUrl(null)
    this.#wallpaperSha = null
    if (this.value.wallpaper === 'custom') this.update({ wallpaper: 'preset:bloom' })
  }

  close() {
    this.#closed = true
    if (this.#timer) clearTimeout(this.#timer)
    this.#timer = null
    // Behind a save still on its way, whose changes are then stored.
    void this.#saving.then(async () => {
      if (!this.#read || this.#unsaved.length === 0) return
      await this.#storage.savePreferences($state.snapshot(this.value) as DeskPreferences).catch(() => {})
    })
    this.#setWallpaperUrl(null)
  }

  #setWallpaperUrl(url: string | null) {
    if (this.wallpaperUrl) URL.revokeObjectURL(this.wallpaperUrl)
    this.wallpaperUrl = url
  }
}
