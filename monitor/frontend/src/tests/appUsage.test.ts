import { beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/svelte'
import { get } from 'svelte/store'
import AppUsage from '../desk/apps/settings/AppUsage.svelte'
import { LL, setLocale } from '../i18n/i18n-svelte'
import { loadLocale } from '../i18n/i18n-util.sync'
import { api, ApiError } from '../lib/api'

describe('AppUsage', () => {
  beforeEach(() => {
    cleanup()
    vi.restoreAllMocks()
    loadLocale('en')
    setLocale('en')
  })

  it('shows what an app used and how often its probes run', async () => {
    const total = { calls: 41, unanswered: 2, cpu_us: 1_520_000, max_cpu_us: 4_200, wall_us: 2_000_000, max_wall_us: 9_000 }
    vi.spyOn(api, 'appUsage').mockResolvedValue({
      usage: { since_secs: 60, peak_memory: 2048, total },
      probes: [{ id: 'cpu', focused_secs: 3, background_secs: 10 }],
    })
    render(AppUsage, { id: 'acme.notes' })
    const ll = get(LL)
    await screen.findByText(ll.settingsAppUsage())
    for (const text of [
      '1.5 s',
      ll.settingsAppUsageLongest({ time: '4.2 ms' }),
      '2.0 KiB',
      '41',
      ll.settingsAppUsageUnanswered({ count: 2 }),
      ll.settingsAppUsageEvery({ background: '10s', focused: '3s' }),
    ]) {
      screen.getByText(text)
    }
  })

  it('is not there for an app that was not called, or an agent that does not count', async () => {
    const asked = vi.spyOn(api, 'appUsage').mockResolvedValue({ usage: null, probes: [] })
    const { container, unmount } = render(AppUsage, { id: 'acme.notes' })
    await vi.waitFor(() => expect(asked).toHaveBeenCalledWith('acme.notes'))
    await asked.mock.results[0].value
    expect(container.textContent?.trim()).toBe('')
    unmount()

    asked.mockRejectedValue(new ApiError('not_found', 404))
    const old = render(AppUsage, { id: 'acme.notes' })
    await vi.waitFor(() => expect(asked).toHaveBeenCalledTimes(2))
    expect(old.container.textContent?.trim()).toBe('')
  })
})
