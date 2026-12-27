import { describe, it, expect, beforeEach, vi } from 'vitest'
import { render, fireEvent } from '@testing-library/svelte'
import DeskIconsHarness from './fixtures/DeskIconsHarness.svelte'
import { Desk } from '../desk/deskState.svelte'
import { DeskPrefs } from '../desk/prefs.svelte'
import { BrowserStorage } from '../desk/storage'
import { servers } from '../lib/servers.svelte'

beforeEach(() => {
  servers.list = [{ id: 'local', url: '', token: 't' }]
  servers.currentId = 'local'
})

describe('DeskIcons', () => {
  it('takes the keys typed into a name as the name, not as the icon', async () => {
    const desk = new Desk({ id: 'local', url: '', token: 't' })
    desk.prefs = new DeskPrefs(new BrowserStorage('local'))
    desk.prefs.value = { ...desk.prefs.value, icons: [{ id: 'i1', kind: 'app', app_id: 'serverbox.settings', label: '' }] }
    const open = vi.spyOn(desk, 'open').mockReturnValue(null)
    const { container } = render(DeskIconsHarness, { desk })
    const icon = container.querySelector<HTMLElement>('[data-desk-icon="i1"]')!
    await fireEvent.keyDown(icon, { key: 'F2' })
    const name = await vi.waitFor(() => {
      const field = container.querySelector<HTMLInputElement>('[data-rename="i1"]')
      if (!field) throw new Error('not being renamed')
      return field
    })

    // The Enter that takes an input method's suggestion.
    await fireEvent.input(name, { target: { value: 'She' } })
    await fireEvent.keyDown(name, { key: 'Enter', isComposing: true })
    expect(container.querySelector('[data-rename="i1"]')).not.toBeNull()

    await fireEvent.input(name, { target: { value: 'Setup' } })
    await fireEvent.keyDown(name, { key: 'F2' })
    expect(name.value).toBe('Setup')
    await fireEvent.keyDown(name, { key: 'Enter' })
    expect(desk.prefs.value.icons[0].label).toBe('Setup')
    expect(open).not.toHaveBeenCalled()

    await fireEvent.keyDown(icon, { key: 'Enter' })
    expect(open).toHaveBeenCalledTimes(1)
  })
})
