import { get } from 'svelte/store'
import { describe, it, expect, vi, beforeEach } from 'vitest'
import { render, screen, fireEvent, waitFor } from '@testing-library/svelte'
import '@testing-library/jest-dom/vitest'
import SettingsWindowHarness from './fixtures/SettingsWindowHarness.svelte'
import { Desk } from '../desk/deskState.svelte'
import { isSection, resolveSection, SETTINGS_SECTIONS } from '../desk/apps/settings/sections'
import { LL } from '../i18n/i18n-svelte'
import { api } from '../lib/api'
import { capabilitiesStore } from '../lib/capabilities.svelte'
import { servers } from '../lib/servers.svelte'
import type { Capabilities, SettingsView } from '../types'

vi.mock('../lib/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../lib/api')>()),
  api: {
    getSettings: vi.fn(),
    updateSettings: vi.fn(),
    getCustomCmds: vi.fn(),
    getPush: vi.fn(),
    listApiTokens: vi.fn(),
    getMcpPolicy: vi.fn(),
    revokeApiToken: vi.fn(),
    // The host card is optional: unread here.
    getMetrics: () => Promise.reject(new Error('not in this test')),
  },
}))

const mocked = vi.mocked(api)
const ll = get(LL)

// jsdom has no Web Animations API, which `in:fade` reaches for; the settings
// panel must still render (that is the observable part).
Element.prototype.animate ??= function (this: Element) {
  return { cancel() {}, playState: 'idle' } as unknown as Animation
}

const settingsView = (): SettingsView => ({
  interval_seconds: 5,
  extended_interval_secs: null,
  idle_pause_enabled: true,
  idle_pause_threshold_secs: null,
  rules: [],
  data_retention: null,
  cors_allowed_origins: [],
  live_fields: ['interval_seconds'],
  data_retention_defaults: {
    metrics_days: 7,
    alerts_days: 30,
    cleanup_interval_hours: 24,
    max_db_size_mb: 0,
  },
})

const caps = (ok: boolean): Capabilities =>
  ({
    features: ['agent_mode', 'mcp'],
    access: ok ? { ok } : { ok, why: 'insecure_transport' },
  }) as unknown as Capabilities

/// A desk with one Settings window open, so `useWindow()` answers its handle.
function deskWith(appState: unknown): { desk: Desk; id: string } {
  const desk = new Desk({ id: 'local', url: '', token: 't' })
  const id = desk.open('serverbox.settings', { appState })
  if (!id) throw new Error('the settings window did not open')
  return { desk, id }
}

const appStateOf = (desk: Desk, id: string): unknown => desk.windows.get(id)?.appState

beforeEach(() => {
  vi.clearAllMocks()
  servers.list = [{ id: 'local', url: '', token: 't' }]
  servers.currentId = 'local'
  capabilitiesStore.byServer = { local: caps(true) }
  mocked.getSettings.mockResolvedValue(settingsView())
  mocked.getCustomCmds.mockResolvedValue({ commands: [], editable: true })
  mocked.getPush.mockResolvedValue({
    pushes: [],
    push_rate: null,
    push_types: ['webhook'],
    applies_on_restart: true,
  })
  mocked.listApiTokens.mockResolvedValue([])
  mocked.getMcpPolicy.mockResolvedValue({
    scopes: ['read', 'fs_read', 'fs_write', 'exec', 'container', 'virt', 'stacks', 'power'],
    commands: { mode: 'allow_all', allow: [], deny: [] },
    config_scopes: ['read', 'fs_read', 'fs_write', 'exec', 'container', 'virt', 'stacks', 'power'],
  })
})

describe('settings sections', () => {
  it('knows its own sections and nothing else', () => {
    expect([...SETTINGS_SECTIONS]).toEqual(['general', 'appearance', 'apps', 'account', 'server', 'mcp', 'backup', 'agent'])
    expect(isSection('server')).toBe(true)
    expect(isSection('Server')).toBe(false)
    expect(isSection(null)).toBe(false)
  })

  it('reads the section a window asked for, and falls back to general', () => {
    expect(resolveSection({ section: 'appearance' })).toBe('appearance')
    expect(resolveSection({ section: 'nonsense' })).toBe('general')
    expect(resolveSection({ path: '/etc' })).toBe('general')
    expect(resolveSection(null)).toBe('general')
  })
})

describe('settings app', () => {
  it('shows the section the window was opened at', async () => {
    const { desk, id } = deskWith({ section: 'server' })
    render(SettingsWindowHarness, { desk, id })

    expect(await screen.findByRole('heading', { level: 1, name: (name) => name.includes(ll.serverSettings()) })).toBeInTheDocument()
  })

  it('keeps a custom command being edited when the settings above it are saved', async () => {
    mocked.getCustomCmds.mockResolvedValue({ commands: [{ name: 'disk', cmd: 'df -h' }], editable: true })
    mocked.updateSettings.mockResolvedValue(undefined as never)
    const { desk, id } = deskWith({ section: 'server' })
    render(SettingsWindowHarness, { desk, id })

    const name = await screen.findByLabelText(ll.customCmdName())
    await fireEvent.input(name, { target: { value: 'disks of this box' } })
    // The page's own Save is in its header, before the commands' one.
    await fireEvent.click(screen.getAllByRole('button', { name: ll.save() })[0])

    expect(await screen.findByText(ll.settingsSaved())).toBeInTheDocument()
    expect(mocked.updateSettings).toHaveBeenCalled()
    await waitFor(() => expect(mocked.getSettings).toHaveBeenCalledTimes(2))
    expect(await screen.findByLabelText(ll.customCmdName())).toHaveValue('disks of this box')
  })

  it('saves the numbers typed into it, and none for a field that was emptied', async () => {
    const stored = settingsView()
    mocked.getSettings.mockResolvedValue({
      ...stored,
      extended_interval_secs: 60,
      idle_pause_threshold_secs: 40,
      data_retention: { ...stored.data_retention_defaults },
    })
    mocked.updateSettings.mockResolvedValue(undefined as never)
    const { desk, id } = deskWith({ section: 'server' })
    render(SettingsWindowHarness, { desk, id })
    const page = () => screen.getAllByRole('button', { name: ll.save() })[0]
    const type = async (was: string, value: string) =>
      fireEvent.input(await screen.findByDisplayValue(was), { target: { value } })

    await type('5', '7')
    await type('60', '90')
    await type('40', '')
    await type('30', '14')
    await fireEvent.click(page())
    await waitFor(() => expect(mocked.updateSettings).toHaveBeenCalledTimes(1))
    expect(mocked.updateSettings.mock.calls[0][0]).toMatchObject({
      interval_seconds: 7,
      extended_interval_secs: 90,
      idle_pause_threshold_secs: null,
      data_retention: { metrics_days: 7, alerts_days: 14, cleanup_interval_hours: 24, max_db_size_mb: 0 },
    })
    expect(await screen.findByText(ll.settingsSaved())).toBeInTheDocument()

    // An emptied size cap is an error, not a cap of none.
    await fireEvent.input(screen.getByDisplayValue('0'), { target: { value: '' } })
    await fireEvent.click(page())
    expect(await screen.findByText(ll.retentionInvalid(), { exact: false })).toBeInTheDocument()
    expect(mocked.updateSettings).toHaveBeenCalledTimes(1)
  })

  it('does not save over settings another browser changed, and offers those', async () => {
    mocked.getSettings.mockResolvedValue({ ...settingsView(), revision: 'r1' })
    mocked.updateSettings.mockRejectedValueOnce(Object.assign(new Error(ll.changedElsewhere()), { code: 'changed_elsewhere' }))
    const { desk, id } = deskWith({ section: 'server' })
    render(SettingsWindowHarness, { desk, id })
    await fireEvent.input(await screen.findByDisplayValue('5'), { target: { value: '7' } })
    const save = () => screen.getAllByRole('button', { name: ll.save() })[0]
    await fireEvent.click(save())
    expect(await screen.findByText(ll.changedElsewhere())).toBeInTheDocument()
    expect(mocked.updateSettings).toHaveBeenLastCalledWith(expect.objectContaining({ interval_seconds: 7 }), 'r1')

    mocked.getSettings.mockResolvedValue({ ...settingsView(), interval_seconds: 9, revision: 'r2' })
    await fireEvent.click(screen.getByRole('button', { name: ll.refresh() }))
    expect(await screen.findByDisplayValue('9')).toBeInTheDocument()
    expect(screen.queryByText(ll.changedElsewhere())).toBeNull()
    await fireEvent.click(save())
    await waitFor(() => expect(mocked.updateSettings).toHaveBeenLastCalledWith(expect.objectContaining({ interval_seconds: 9 }), 'r2'))
  })

  it('keeps a push channel being added when the settings around it are saved', async () => {
    mocked.updateSettings.mockResolvedValue(undefined as never)
    const { desk, id } = deskWith({ section: 'server' })
    render(SettingsWindowHarness, { desk, id })

    await fireEvent.click(await screen.findByRole('button', { name: ll.addPush() }))
    await fireEvent.input(await screen.findByLabelText('url'), { target: { value: 'https://hook.example/x' } })
    await fireEvent.click(screen.getAllByRole('button', { name: ll.save() })[0])

    expect(await screen.findByText(ll.settingsSaved())).toBeInTheDocument()
    await waitFor(() => expect(mocked.getSettings).toHaveBeenCalledTimes(2))
    expect(screen.getByLabelText('url')).toHaveValue('https://hook.example/x')
  })

  it('writes the chosen section to the window and shows its panel', async () => {
    const { desk, id } = deskWith({ section: 'general' })
    render(SettingsWindowHarness, { desk, id })

    await fireEvent.click(screen.getByRole('button', { name: ll.serverSettings() }))

    expect(appStateOf(desk, id)).toEqual({ section: 'server' })
    expect(await screen.findByRole('heading', { level: 1, name: (name) => name.includes(ll.serverSettings()) })).toBeInTheDocument()
  })

  it('follows a second open that asks for another section', async () => {
    const { desk, id } = deskWith({ section: 'general' })
    render(SettingsWindowHarness, { desk, id })

    desk.windows.setAppState(id, { section: 'account' })

    expect(await screen.findByRole('heading', { level: 1, name: ll.settingsAccount() })).toBeInTheDocument()
  })

  it('changes the password where the account may act over this link', async () => {
    const { desk, id } = deskWith({ section: 'account' })
    render(SettingsWindowHarness, { desk, id })

    expect(await screen.findByRole('button', { name: ll.settingsChange() })).toBeInTheDocument()
  })

  it('says why neither the password nor the agent settings change over a plaintext link', async () => {
    capabilitiesStore.byServer = { local: caps(false) }
    const { desk, id } = deskWith({ section: 'server' })
    render(SettingsWindowHarness, { desk, id })

    expect(await screen.findByText(ll.whyInsecureTransport())).toBeInTheDocument()
    expect(mocked.getSettings).not.toHaveBeenCalled()

    desk.windows.setAppState(id, { section: 'account' })
    expect(await screen.findByRole('heading', { level: 1, name: ll.settingsAccount() })).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: ll.settingsChange() })).toBeNull()
  })

  it('offers Agent mode only where the account may act over this link', () => {
    capabilitiesStore.byServer = { local: caps(false) }
    const { desk, id } = deskWith({ section: 'agent' })
    render(SettingsWindowHarness, { desk, id })

    expect(screen.queryByRole('button', { name: ll.settingsAgent() })).toBeNull()
    expect(screen.queryByRole('button', { name: ll.mcpAccess() })).toBeNull()
    // The section it asked for is not offered, so it falls back rather than
    // showing a panel with nothing in it.
    expect(screen.getByRole('heading', { level: 1, name: ll.settingsAccount() })).toBeInTheDocument()
  })

  it('opens MCP access as its own top-level section when supported', async () => {
    const { desk, id } = deskWith({ section: 'mcp' })
    render(SettingsWindowHarness, { desk, id })

    expect(await screen.findByRole('heading', { level: 1, name: ll.mcpAccess() })).toBeInTheDocument()
    expect(await screen.findByText(ll.mcpGlobalPolicy())).toBeInTheDocument()
    expect(screen.getByText(ll.mcpTokens())).toBeInTheDocument()
  })

  it('keeps a policy being edited when a token is revoked beside it', async () => {
    mocked.listApiTokens.mockResolvedValueOnce([
      { id: 7, name: 'laptop', scopes: ['read'], commands: { mode: 'allow_all', allow: [], deny: [] }, created_at: '2026-10-01 00:00:00', expires_at: '2027-10-01 00:00:00', last_used_at: null, last_used_ip: null, expired: false },
    ])
    mocked.revokeApiToken.mockResolvedValue(undefined as never)
    const { desk, id } = deskWith({ section: 'mcp' })
    render(SettingsWindowHarness, { desk, id })
    await fireEvent.input(await screen.findByLabelText(ll.settingsAgentRulesDeny()), { target: { value: 'reboot *' } })
    await fireEvent.click(await screen.findByRole('button', { name: ll.mcpRevoke() }))
    await fireEvent.click(screen.getByRole('button', { name: ll.mcpConfirmRevoke() }))
    await waitFor(() => expect(mocked.getMcpPolicy).toHaveBeenCalledTimes(2))
    await waitFor(() => expect(screen.queryByText('laptop')).toBeNull())
    expect(await screen.findByLabelText(ll.settingsAgentRulesDeny())).toHaveValue('reboot *')
  })
})

describe('settings pages of other apps', () => {
  it('lists every app under Apps, each opening a page of its own run as that app', async () => {
    const { registerApp } = await import('../desk/sys')
    const { BrowserStorage } = await import('../desk/storage')
    const { DeskPrefs } = await import('../desk/prefs.svelte')
    const { AppData } = await import('../desk/appData')
    const off = registerApp({
      publisher: 'acme', name: 'greeter',
      title: 'Greeter',
      glyph: 'waving_hand',
      tone: 'amber',
      load: () => import('./fixtures/AppSettingsPage.svelte'),
      settings: () => import('./fixtures/AppSettingsPage.svelte'),
    })
    const { desk, id } = deskWith({ section: 'apps' })
    const storage = new BrowserStorage(`test-${crypto.randomUUID()}`)
    desk.prefs = new DeskPrefs(storage)
    desk.appData = new AppData(storage)
    render(SettingsWindowHarness, { desk, id })

    // A row in the list opens the app's page, kept in the window's state.
    await fireEvent.click(await screen.findByRole('button', { name: /^Greeter/ }))
    expect(desk.windows.get(id)?.appState).toEqual({ section: 'apps', app: 'acme.greeter' })
    expect(await screen.findByRole('heading', { name: 'Greeter' })).toBeInTheDocument()
    expect(screen.getByRole('switch', { name: ll.settingsAppShowInDock() })).toBeInTheDocument()
    // Its own preferences, in that page.
    await fireEvent.click(await screen.findByRole('button', { name: 'Save greeting' }))
    expect(await screen.findByText('saved: hi')).toBeInTheDocument()
    // Kept as the app's, not Settings'.
    expect(await desk.appData.for('acme.greeter').get('greeting')).toBe('hi')
    expect(await desk.appData.for('settings').keys()).toEqual([])

    // Without an app, the list again.
    desk.windows.setAppState(id, { section: 'apps' })
    expect(await screen.findByText(ll.settingsAppList())).toBeInTheDocument()
    off()
  })
})
