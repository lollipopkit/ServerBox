import { get } from 'svelte/store'
import { describe, it, expect, vi } from 'vitest'
import { render, screen, fireEvent } from '@testing-library/svelte'
import '@testing-library/jest-dom/vitest'
import { deskApi, type InstalledTheme, type PackageTheme } from '../desk/deskApi'
import { DeskPrefs } from '../desk/prefs.svelte'
import { BrowserStorage } from '../desk/storage'
import { DeskThemes } from '../desk/themes.svelte'
import { css, themeDark, themeOf, themeValue, themeVars, themeWallpaper } from '../desk/themeStyle'
import ThemesGroup from '../desk/apps/settings/ThemesGroup.svelte'
import { LL } from '../i18n/i18n-svelte'

const ll = get(LL)
const role = (base: number) => (name: string) => base + name.length
function theme(over: Partial<PackageTheme> = {}): PackageTheme {
  const light: Record<string, number> = {}
  const dark: Record<string, number> = {}
  for (const r of ['primary', 'onPrimary', 'primaryContainer', 'onPrimaryContainer', 'error', 'onError', 'errorContainer', 'surface', 'surfaceDim', 'surfaceBright', 'surfaceContainerLowest', 'surfaceContainerLow', 'surfaceContainer', 'surfaceContainerHigh', 'surfaceContainerHighest', 'onSurface', 'onSurfaceVariant', 'outline', 'outlineVariant']) {
    light[r] = (0xff000000 | role(0x100000)(r)) >>> 0
    dark[r] = (0xff000000 | role(0x200000)(r)) >>> 0
  }
  light.primary = 0xff6750a4
  return {
    variant: null,
    modes: ['light', 'dark'],
    mode: 0,
    seed: 0xff6750a4,
    schemeLight: light,
    schemeDark: dark,
    accentTones: { 10: 0xff21005d, 20: 0xff381e72, 40: 0xff6750a4, 90: 0xffeaddff },
    neutralTones: { 10: 0xff1d1b20 },
    background: { style: 'none', opacity: 1, blur: 0, tile: 0 },
    shapes: { card: 12, tile: 8, button: 20 },
    components: {},
    density: null,
    ...over,
  }
}

function pkg(id: string, themes: PackageTheme[], name = id): InstalledTheme {
  const p = { installationId: id, id: `com.example.${id}`, name, schemaMin: 1, schemaMax: 3, themes }
  return { installationId: id, id: p.id, name, installedAt: '', package: p }
}

describe('themeStyle', () => {
  it('writes colors as hex, or rgba when translucent', () => {
    expect(css(0xff6750a4)).toBe('#6750a4')
    expect(css(0x806750a4)).toBe('rgba(103, 80, 164, 0.502)')
  })

  it('maps palettes, roles by brightness and shapes onto the tokens', () => {
    const t = theme()
    const light = themeVars(t, false)
    expect(light['--berry-40']).toBe('#6750a4')
    expect(light['--ink-10']).toBe('#1d1b20')
    expect(light['--color-accent']).toBe('#6750a4')
    expect(light['--surface-window']).toBe(css(t.schemeLight.surface))
    expect(light['--shape-card']).toBe('12px')
    // A list tile has no counterpart in the desk: its rows keep the design system's.
    expect(light['--shape-tile']).toBeUndefined()
    expect(light['--shape-button']).toBe('20px')
    // What is drawn on the accent or the danger colour, shadows and the scrim
    // follow the theme too.
    expect(light['--text-on-accent']).toBe(css(t.schemeLight.onPrimary))
    expect(light['--text-on-danger']).toBe(css(t.schemeLight.onError))
    expect(light['--shadow-ink']).toBe('#381e72')
    expect(light['--shadow-ink-deep']).toBe('#21005d')
    expect(light['--scrim']).toBe('color-mix(in srgb, #21005d 28%, transparent)')
    expect(themeVars(t, true)['--scrim']).toBeUndefined()
    // The design system's radius scale is shared by every control.
    expect(Object.keys(light).some((k) => k.startsWith('--radius-'))).toBe(false)
    const dark = themeVars(t, true)
    expect(dark['--surface-window']).toBe(css(t.schemeDark.surfaceContainerLow))
    expect(dark['--icon-soft-bg']).toBe(css(t.schemeDark.primaryContainer))
    expect(light['--icon-soft-bg']).toBeUndefined()
  })

  it('holds a theme with one mode at it', () => {
    expect(themeDark(theme({ modes: ['dark'] }), false)).toBe(true)
    expect(themeDark(theme({ modes: ['light'] }), true)).toBe(false)
    expect(themeDark(theme(), true)).toBe(true)
  })

  it('draws a background only when the theme has one, and its image once loaded', () => {
    expect(themeWallpaper(theme(), false, null)).toBeNull()
    expect(themeWallpaper(theme({ background: { style: 'gradient', opacity: 1, blur: 0, tile: 0 } }), false, null)?.image).toBeNull()
    const image = theme({ background: { style: 'image', opacity: 0.4, blur: 3, tile: 64 } })
    expect(themeWallpaper(image, false, null)).toEqual({ ground: css(image.schemeLight.surface), image: null })
    expect(themeWallpaper(image, true, 'blob:x')?.image).toEqual({ url: 'blob:x', opacity: 0.4, blur: 3, tile: 64 })
  })

  it('names a theme by installation and variant, falling back to the first variant', () => {
    const trans = theme({ variant: { key: 'trans', name: 'Trans' } })
    const rainbow = theme({ variant: { key: 'rainbow', name: 'Rainbow' } })
    const packages = [pkg('a', [theme()]), pkg('b', [rainbow, trans])]
    expect(themeValue('b', trans)).toBe('b#trans')
    expect(themeValue('a', packages[0].package.themes[0])).toBe('a')
    expect(themeOf(packages, 'b#trans')?.theme).toBe(trans)
    expect(themeOf(packages, 'b#gone')?.theme).toBe(rainbow)
    expect(themeOf(packages, 'a')?.pkg.installationId).toBe('a')
    expect(themeOf(packages, 'c')).toBeNull()
    expect(themeOf(packages, null)).toBeNull()
  })
})

describe('DeskThemes', () => {
  const variant = (key: string, over: Partial<PackageTheme> = {}) => theme({ variant: { key, name: key }, ...over })
  /// A version of the same package: another file, so another installation.
  const version = (installationId: string, themes: PackageTheme[]): InstalledTheme => ({ ...pkg(installationId, themes), id: 'com.example.pride' })

  function desk(...before: InstalledTheme[]) {
    const prefs = new DeskPrefs(new BrowserStorage('local'))
    const themes = new DeskThemes({ id: 'local', url: '', token: 't' }, prefs)
    themes.installed = before
    return { prefs, themes }
  }

  /// The agent keeps one version of a package.
  async function install(themes: DeskThemes, next: InstalledTheme) {
    vi.spyOn(deskApi, 'installTheme').mockResolvedValue(next)
    vi.spyOn(deskApi, 'themes').mockResolvedValue([...themes.installed.filter((t) => t.id !== next.id), next])
    await themes.install(new Blob())
  }

  it('draws the desk with a package that is new here', async () => {
    const { prefs, themes } = desk()
    await install(themes, version('v1', [variant('rainbow'), variant('trans')]))
    expect(prefs.value.theme).toBe('v1#rainbow')
  })

  it('stays on the chosen variant, and its wallpaper, in a new version', async () => {
    const gradient = { style: 'gradient' as const, opacity: 1, blur: 0, tile: 0 }
    const { prefs, themes } = desk(version('v1', [variant('rainbow'), variant('trans')]))
    prefs.value = { ...prefs.value, theme: 'v1#trans', wallpaper: 'preset:bloom' }
    await install(themes, version('v2', [variant('rainbow', { background: gradient }), variant('trans', { background: gradient })]))
    expect(prefs.value).toMatchObject({ theme: 'v2#trans', wallpaper: 'preset:bloom' })

    await install(themes, version('v3', [variant('rainbow')]))
    expect(prefs.value.theme).toBe('v3#rainbow')
  })

  it('leaves the desk on another theme when a package is updated', async () => {
    const { prefs, themes } = desk(pkg('other', [theme()]), version('v1', [variant('rainbow')]))
    prefs.value = { ...prefs.value, theme: 'other' }
    await install(themes, version('v2', [variant('rainbow')]))
    expect(prefs.value.theme).toBe('other')
  })

  it("asks for a background again after it could not be read, and does not fail over it", async () => {
    const { prefs, themes } = desk()
    const image = theme({ background: { style: 'image', opacity: 1, blur: 0, tile: 0 } })
    vi.spyOn(deskApi, 'themes').mockResolvedValue([pkg('a', [image])])
    const read = vi.spyOn(deskApi, 'themeBackgroundUrl').mockRejectedValueOnce(new TypeError('Failed to fetch')).mockResolvedValueOnce('blob:bg')
    prefs.value = { ...prefs.value, theme: 'a' }
    await themes.load()
    await vi.waitFor(() => expect(read).toHaveBeenCalledTimes(1))
    await themes.load()
    await vi.waitFor(() => expect(themes.backgroundUrl).toBe('blob:bg'))
  })
})

describe('ThemesGroup', () => {
  function fake(installed: InstalledTheme[]) {
    return { installed, select: vi.fn(), remove: vi.fn(async () => {}), install: vi.fn() } as unknown as DeskThemes & {
      select: ReturnType<typeof vi.fn>
      remove: ReturnType<typeof vi.fn>
    }
  }

  it('lists a row per variant, marks the selection and selects one', async () => {
    const trans = theme({ variant: { key: 'trans', name: 'Trans' }, modes: ['dark'] })
    const themes = fake([pkg('p', [theme({ variant: { key: 'rainbow', name: 'Rainbow' } }), trans], 'Pride')])
    render(ThemesGroup, { themes, selected: 'p#rainbow', onstore: vi.fn() })
    expect(screen.getByRole('radio', { name: 'Pride · Rainbow' })).toBeChecked()
    expect(screen.getByText(ll.settingsThemeDarkOnly())).toBeInTheDocument()
    await fireEvent.click(screen.getByRole('radio', { name: 'Pride · Trans' }))
    expect(themes.select).toHaveBeenCalledWith('p', trans)
    await fireEvent.click(screen.getByRole('radio', { name: ll.settingsThemeDefault() }))
    expect(themes.select).toHaveBeenCalledWith(null, null)
  })

  it('removes a package once, from its first row, and opens the store', async () => {
    const themes = fake([pkg('p', [theme({ variant: { key: 'a', name: 'A' } }), theme({ variant: { key: 'b', name: 'B' } })], 'Pride')])
    const onstore = vi.fn()
    render(ThemesGroup, { themes, selected: null, onstore })
    const removes = screen.getAllByRole('button', { name: ll.settingsThemeRemove({ name: 'Pride' }) })
    expect(removes).toHaveLength(1)
    await fireEvent.click(removes[0])
    expect(themes.remove).toHaveBeenCalledWith('p')
    await fireEvent.click(screen.getByRole('button', { name: (name) => name.includes(ll.settingsThemeStore()) }))
    expect(onstore).toHaveBeenCalled()
  })
})
