/// The theme packages this account installed on the agent (`/desk/themes`),
/// which one the desk is drawn with, and its background as a URL an image
/// can load.

import { sessionOf, type ServerEntry } from '../lib/servers.svelte'
import { crossfade, theme as appearance } from '../lib/theme.svelte'
import { deskApi, type InstalledTheme, type PackageTheme, type StoreItem, type ThemeStoreView } from './deskApi'
import type { DeskPrefs } from './prefs.svelte'
import { themeDark, themeOf, themeValue, themeVars } from './themeStyle'

export type { InstalledTheme, PackageTheme, StoreItem, ThemeStoreView }
export { css, themeDark, themeValue, themeWallpaper } from './themeStyle'

export class DeskThemes {
  installed = $state<InstalledTheme[]>([])
  loaded = $state(false)
  /// The active theme's background, while it has one.
  backgroundUrl = $state<string | null>(null)
  #entry: ServerEntry
  #prefs: DeskPrefs
  #backgroundFor: string | null = null
  #bgSeq = 0

  constructor(entry: ServerEntry, prefs: DeskPrefs) {
    this.#entry = sessionOf(entry)
    this.#prefs = prefs
  }

  /// The package and theme the desk is drawn with, or null.
  get active(): { pkg: InstalledTheme; theme: PackageTheme } | null {
    return themeOf(this.installed, this.#prefs.value.theme)
  }

  /// The tokens the active theme draws the desk with in [dark] or light (a
  /// theme with one mode keeps it), or null for the design system's own. The
  /// desk sets them on its root; installed apps get them through the bridge.
  vars(dark: boolean): Record<string, string> | null {
    const active = this.active
    return active ? themeVars(active.theme, themeDark(active.theme, dark)) : null
  }

  async load() {
    try {
      this.installed = await deskApi.themes(this.#entry)
    } catch {
      // What was listed stands.
    }
    this.loaded = true
    // Beside the rest: the desk does not wait for a picture.
    void this.#syncBackground()
  }

  /// Installs a `.fsbt`; a refused package throws with the app's reason.
  install(file: Blob): Promise<InstalledTheme> {
    return this.#take(() => deskApi.installTheme(this.#entry, file))
  }

  /// A package new here is what the desk is drawn with from now on. A new
  /// version takes the place of the one before and changes no choice: the desk
  /// stays on the variant it had, or on another package's theme.
  async #take(install: () => Promise<InstalledTheme>): Promise<InstalledTheme> {
    const known = this.installed.map((p) => p.id)
    const chosen = this.active
    const chosenTheme = this.#prefs.value.theme
    const installed = await install()
    await this.load()
    const themes = installed.package.themes
    if (!known.includes(installed.id)) {
      if (themes[0]) this.select(installed.installationId, themes[0])
    } else if (chosen?.pkg.id === installed.id && this.#prefs.value.theme === chosenTheme) {
      const same = themes.find((t) => t.variant?.key === chosen.theme.variant?.key) ?? themes[0]
      if (same) this.#prefs.update({ theme: themeValue(installed.installationId, same) })
      void this.#syncBackground()
    }
    return installed
  }

  /// The theme store as the agent last read it, or read again.
  store(refresh = false): Promise<ThemeStoreView> {
    return deskApi.themeStore(this.#entry, refresh)
  }

  installFromStore(item: StoreItem, version: string): Promise<InstalledTheme> {
    return this.#take(() => deskApi.installFromStore(this.#entry, item, version))
  }

  async remove(installationId: string) {
    await deskApi.removeTheme(this.#entry, installationId)
    // The agent let go of a selection of it; so does this copy.
    if (this.#prefs.value.theme?.split('#')[0] === installationId) {
      this.#prefs.value = {
        ...this.#prefs.value,
        theme: null,
        wallpaper: this.#prefs.value.wallpaper === 'theme' ? 'preset:bloom' : this.#prefs.value.wallpaper,
      }
    }
    await this.load()
  }

  /// Draws the desk with [theme] of [installationId], or the design
  /// system's own for null. As the app does: the theme's background becomes
  /// the wallpaper, and its preferred brightness the mode unless it locks one.
  select(installationId: string | null, theme: PackageTheme | null) {
    crossfade(() => this.#select(installationId, theme))
    void this.#syncBackground()
  }

  #select(installationId: string | null, theme: PackageTheme | null) {
    const wallpaper = this.#prefs.value.wallpaper
    if (!installationId || !theme) {
      this.#prefs.update({ theme: null, wallpaper: wallpaper === 'theme' ? 'preset:bloom' : wallpaper })
    } else {
      const drawn = theme.background.style !== 'none'
      this.#prefs.update({
        theme: themeValue(installationId, theme),
        wallpaper: drawn ? 'theme' : wallpaper === 'theme' ? 'preset:bloom' : wallpaper,
      })
      if (theme.modes.length > 1) appearance.set(theme.mode === 1 ? 'light' : theme.mode === 2 ? 'dark' : 'system')
    }
  }

  /// Fetches the active theme's background again when the theme changed.
  async #syncBackground() {
    const active = this.active
    const key = active && active.theme.background.style === 'image' ? themeValue(active.pkg.installationId, active.theme) : null
    if (key === this.#backgroundFor) return
    const seq = ++this.#bgSeq
    this.#backgroundFor = key
    let url: string | null = null
    if (active && key) {
      try {
        url = await deskApi.themeBackgroundUrl(this.#entry, active.pkg.installationId, active.theme.variant?.key ?? null)
      } catch {
        // Drawn without its picture; the next load asks for it again.
        if (seq === this.#bgSeq) this.#backgroundFor = null
        else return
      }
    }
    // Another theme (or close) superseded this request while it loaded.
    if (seq !== this.#bgSeq) {
      if (url) URL.revokeObjectURL(url)
      return
    }
    if (this.backgroundUrl) URL.revokeObjectURL(this.backgroundUrl)
    this.backgroundUrl = url
  }

  /// Follows a preferences change made elsewhere (another tab).
  preferencesChanged() {
    void this.#syncBackground()
  }

  close() {
    this.#bgSeq++
    if (this.backgroundUrl) URL.revokeObjectURL(this.backgroundUrl)
    this.backgroundUrl = null
    this.#backgroundFor = null
  }
}
