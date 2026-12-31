import { beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/svelte'
import { get } from 'svelte/store'
import AppSettingsDialog from '../desk/apps/settings/AppSettingsDialog.svelte'
import { LL, setLocale } from '../i18n/i18n-svelte'
import { loadLocale } from '../i18n/i18n-util.sync'
import { api, ApiError } from '../lib/api'
import type { AppSetting } from '../types'

const FORM: AppSetting[] = [
  { key: 'endpoint', title: { en: 'Endpoint' }, description: 'Where to', type: 'string', required: true, value: null, set: false },
  { key: 'every', title: 'Every', type: 'number', min: 1, max: 60, integer: true, value: 30, set: false },
  { key: 'verbose', title: 'Verbose', type: 'bool', value: false, set: false },
  { key: 'mode', title: 'Mode', type: 'select', options: [{ value: 'push', title: 'Push' }, { value: 'pull', title: 'Pull' }], value: 'push', set: false },
  { key: 'token', title: 'Token', type: 'secret', value: null, set: true },
]

const field = (name: string) => screen.findByLabelText<HTMLInputElement>(new RegExp(name))

describe('AppSettingsDialog', () => {
  const onclose = vi.fn()

  beforeEach(() => {
    cleanup()
    vi.restoreAllMocks()
    onclose.mockReset()
    loadLocale('en')
    setLocale('en')
    vi.spyOn(api, 'appSettings').mockResolvedValue({ settings: structuredClone(FORM) })
    render(AppSettingsDialog, { appId: 'acme.notes', title: 'Notes', onclose })
  })

  it('sends only changed fields and leaves untouched defaults and kept secrets alone', async () => {
    const save = vi.spyOn(api, 'saveAppSettings').mockResolvedValue({ settings: [] })
    await fireEvent.input(await field('Endpoint'), { target: { value: 'http://a' } })
    await fireEvent.input(await field('Every'), { target: { value: '45' } })
    await fireEvent.click(screen.getByRole('switch', { name: 'Verbose' }))
    await fireEvent.click(screen.getByRole('button', { name: get(LL).save() }))
    await waitFor(() => expect(onclose).toHaveBeenCalled())
    expect(save).toHaveBeenCalledWith(
      'acme.notes',
      { endpoint: 'http://a', every: 45, verbose: true },
      expect.any(AbortSignal),
      ['token'],
    )
  })

  it('clears a secret, surfaces per-field and unmatched problems, and allows clearing optional selects', async () => {
    const save = vi
      .spyOn(api, 'saveAppSettings')
      .mockRejectedValue(
        new ApiError('invalidSettings', 422, 'invalidSettings', {
          error: 'invalidSettings',
          problems: { endpoint: 'required', every: 'outOfRange', legacy_removed: 'unknown' },
        }),
      )
    await fireEvent.input(await field('Every'), { target: { value: 'x9' } })
    expect((await field('Token')).placeholder).toBe(get(LL).settingsAppSettingSet())
    await fireEvent.click(screen.getByRole('button', { name: get(LL).settingsAppRemove() }))
    await fireEvent.click(screen.getByRole('button', { name: get(LL).save() }))
    await screen.findByText(get(LL).settingsAppSettingRequired())
    screen.getByText(get(LL).settingsAppSettingRange({ min: 1, max: 60 }))
    expect(screen.getByRole('alert').textContent).toContain('legacy_removed')
    expect(save).toHaveBeenCalledWith(
      'acme.notes',
      { endpoint: null, every: 'x9', token: '' },
      expect.any(AbortSignal),
      ['token'],
    )
    expect(onclose).not.toHaveBeenCalled()

    await fireEvent.input(await field('Every'), { target: { value: '9' } })
    expect(screen.queryByText(get(LL).settingsAppSettingRange({ min: 1, max: 60 }))).toBeNull()
  })
})
