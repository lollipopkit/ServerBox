import { beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/svelte'
import { get } from 'svelte/store'
import { commandsOn, shortcutText } from '../desk/commands'
import { deskApi } from '../desk/deskApi'
import AppAgentDialog from '../desk/apps/settings/AppAgentDialog.svelte'
import CommandDialog from '../desk/shell/CommandDialog.svelte'
import { matches, parseShortcut } from '../desk/shortcuts'
import { LL, setLocale } from '../i18n/i18n-svelte'
import { loadLocale } from '../i18n/i18n-util.sync'
import { api, ApiError } from '../lib/api'
import type { AppCommand, InstalledApp } from '../types'

const desk = vi.hoisted(() => ({ entry: { id: 'local' }, command: null as unknown }))
vi.mock('../desk/deskState.svelte', () => ({ useDesk: () => desk }))

const app = (over: Partial<InstalledApp>, commands: AppCommand[]): InstalledApp =>
  ({ id: 'acme.notes', approved_permissions: [], manifest: { title: 'Notes', glyph: 'note', commands }, ...over }) as unknown as InstalledApp

const NOTE: AppCommand = { id: 'note', title: { en: 'Take a note' }, contexts: ['server'], args: [{ key: 'text', title: 'Text', type: 'string', required: true, default: 'hi' }] }
const CLEAN: AppCommand = { id: 'clean', title: 'Clean', contexts: ['file', 'server'], destructive: true }
const SHOW: AppCommand = { id: 'show', title: 'Show', contexts: ['global'] }

describe('commands of installed apps', () => {
  it('are offered where they apply, by apps that run', () => {
    const ids = (apps: InstalledApp[], ...kinds: ('file' | 'server' | 'global')[]) => commandsOn(apps, kinds).map((c) => c.command.id)
    const all = [NOTE, CLEAN, SHOW]
    expect(ids([app({}, all)], 'file')).toEqual(['clean'])
    expect(ids([app({}, all)], 'server', 'global')).toEqual(['note', 'clean', 'show'])
    expect(ids([app({ approved_permissions: null }, all)], 'file')).toEqual([])
    expect(ids([app({ stopped: { entry: 'api', fault: 'trap' } }, all)], 'file')).toEqual([])
    expect(ids([app({ revoked: 'x' }, all)], 'file')).toEqual([])
  })

  it('answer their keys', () => {
    const keys = parseShortcut(shortcutText('Mod+Alt+Shift+K'))!
    const press = (over: KeyboardEventInit) => new KeyboardEvent('keydown', { code: 'KeyK', key: 'K', altKey: true, shiftKey: true, ...over })
    expect(matches(keys, press({ ctrlKey: true }))).toBe(true)
    expect(matches(keys, press({ metaKey: true }))).toBe(true)
    expect(matches(keys, press({}))).toBe(false)
  })
})

describe('CommandDialog', () => {
  const show = (command: AppCommand) => {
    const run = { app: app({}, [command]), command, target: { tag: 'server' as const } }
    desk.command = run
    render(CommandDialog, { run })
  }
  const confirm = () => fireEvent.click(screen.getByRole('button', { name: get(LL).confirm() }))

  beforeEach(() => {
    cleanup()
    vi.restoreAllMocks()
    loadLocale('en')
    setLocale('en')
  })

  it('runs one with nothing to ask at once, and shows what it says', async () => {
    const run = vi.spyOn(deskApi, 'runAppCommand').mockResolvedValue({ text: 'All of it' })
    show(SHOW)
    await screen.findByText('All of it')
    expect(run).toHaveBeenCalledWith(desk.entry, 'acme.notes', 'show', { tag: 'server' }, {}, undefined, expect.any(AbortSignal))
    await fireEvent.click(screen.getByRole('button', { name: get(LL).close() }))
    expect(desk.command).toBeNull()
  })

  it('aborts the in-flight request when cancelled', async () => {
    let seenSignal: AbortSignal | undefined
    vi.spyOn(deskApi, 'runAppCommand').mockImplementation((_e, _id, _cmd, _t, _a, _s, signal) => {
      seenSignal = signal
      return new Promise(() => {})
    })
    show(SHOW)
    await waitFor(() => expect(seenSignal).toBeDefined())
    expect(seenSignal?.aborted).toBe(false)
    await fireEvent.click(screen.getByRole('button', { name: get(LL).cancel() }))
    expect(seenSignal?.aborted).toBe(true)
    expect(desk.command).toBeNull()
  })

  it('asks for arguments, at their defaults, until they are taken', async () => {
    const run = vi
      .spyOn(deskApi, 'runAppCommand')
      .mockRejectedValueOnce(new ApiError('x', 422, 'invalidArguments', { problems: { text: 'required' } }))
      .mockResolvedValue({ text: null })
    show(NOTE)
    const text = screen.getByLabelText<HTMLInputElement>('Text')
    expect(text.value).toBe('hi')
    await fireEvent.input(text, { target: { value: '' } })
    expect(run).not.toHaveBeenCalled()
    await confirm()
    await screen.findByText(get(LL).settingsAppSettingRequired())
    await fireEvent.input(text, { target: { value: 'yes' } })
    await confirm()
    await waitFor(() => expect(desk.command).toBeNull())
    expect(run.mock.calls.map((c) => c[4])).toEqual([{ text: null }, { text: 'yes' }])
  })

  it('asks for sudo when the app needs it, and only then', async () => {
    vi.spyOn(deskApi, 'sudoRemembered').mockResolvedValue({ remembered: false })
    const run = vi
      .spyOn(deskApi, 'runAppCommand')
      .mockRejectedValueOnce(new ApiError('x', 403, 'permissionDenied', { message: 'sudo' }))
      .mockResolvedValue({ text: null })
    show(CLEAN)
    expect(screen.queryByLabelText(get(LL).storageSudoPassword())).toBeNull()
    await confirm()
    await fireEvent.input(await screen.findByLabelText(get(LL).storageSudoPassword()), { target: { value: 'pw' } })
    await confirm()
    await waitFor(() => expect(desk.command).toBeNull())
    expect(run.mock.calls.map((c) => c[5])).toEqual([undefined, { password: 'pw', remember: false }])
  })

  it('handles sudo_rejected in response body and clears stale remembered hint', async () => {
    vi.spyOn(deskApi, 'sudoRemembered').mockResolvedValue({ remembered: true })
    vi.spyOn(deskApi, 'runAppCommand')
      .mockRejectedValueOnce(new ApiError('x', 403, 'permissionDenied', { message: 'sudo' }))
      .mockRejectedValueOnce(new ApiError('wrong', 403, undefined, { error: 'sudo_rejected' }))
    show(CLEAN)
    await confirm()
    await screen.findByText(get(LL).deskAppSudoRemembered())
    await waitFor(() => expect(screen.getByRole<HTMLButtonElement>('button', { name: get(LL).confirm() }).disabled).toBe(false))
    await confirm()
    await screen.findByText(get(LL).storageSudoRejected())
    expect(screen.queryByText(get(LL).deskAppSudoRemembered())).toBeNull()
  })
})

describe('AppAgentDialog', () => {
  it('allows what is ticked, of what the manifest calls fit for an agent', async () => {
    cleanup()
    vi.restoreAllMocks()
    const allow = vi.spyOn(api, 'allowAppAgent').mockResolvedValue({} as InstalledApp)
    const [onsaved, onclose] = [vi.fn(async () => {}), vi.fn()]
    const fit = (id: string): AppCommand => ({ id, title: id, contexts: ['server'], agent: true })
    render(AppAgentDialog, { app: app({ sha256: 'abc123', agent_commands: ['one'] }, [fit('one'), fit('two'), CLEAN]), onsaved, onclose })
    expect(screen.queryByRole('switch', { name: 'Clean' })).toBeNull()
    await fireEvent.click(screen.getByRole('switch', { name: 'one' }))
    await fireEvent.click(screen.getByRole('switch', { name: 'two' }))
    await fireEvent.input(screen.getByLabelText(get(LL).currentPassword()), { target: { value: 'pw' } })
    await fireEvent.click(screen.getByRole('button', { name: get(LL).save() }))
    await waitFor(() => expect(onclose).toHaveBeenCalled())
    expect(allow).toHaveBeenCalledWith('acme.notes', ['two'], 'pw', 'abc123')
    expect(onsaved).toHaveBeenCalled()
  })
})
