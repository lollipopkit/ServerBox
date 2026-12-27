/// Per-server capabilities cache — platform-only, doesn't change between
/// samples, so this fetches once per authenticated server (not polled) and
/// is shared between the lock screen (every entry's OS icon), the desk's app
/// availability and the Status app's card gating.

import { getCapabilitiesFor } from './api'
import { servers } from './servers.svelte'
import type { Capabilities } from '../types'

class CapabilitiesStore {
  /// undefined = not fetched yet (or not authenticated); a failed fetch
  /// leaves it undefined too, so the next ensure() call retries
  byServer = $state<Record<string, Capabilities | undefined>>({})

  async ensure(id: string) {
    if (this.byServer[id] !== undefined) return
    await this.refresh(id)
  }

  /// [ensure], asked again until the agent has answered. Returns `true` when
  /// capabilities are settled (known or unsupported on a legacy agent), or
  /// `false` if aborted or unauthenticated (`401`) so callers do not degrade
  /// an authenticated desk to `BrowserStorage`.
  async settle(id: string, signal: AbortSignal): Promise<boolean> {
    let wait = 1000
    while (!signal.aborted && this.byServer[id] === undefined) {
      const outcome = await this.refresh(id)
      if (outcome === 'unauthenticated') return false
      if (outcome !== 'lost') return !signal.aborted
      const slept = await new Promise<boolean>((resolve) => {
        if (signal.aborted) return resolve(false)
        const onAbort = () => {
          clearTimeout(timer)
          resolve(false)
        }
        const timer = setTimeout(() => {
          signal.removeEventListener('abort', onAbort)
          resolve(true)
        }, wait)
        signal.addEventListener('abort', onAbort, { once: true })
      })
      if (!slept) return false
      wait = Math.min(15_000, wait * 2)
    }
    return !signal.aborted
  }

  /// Reads them again, keeping the cached answer until the new one arrives —
  /// what is drawn from them (the dock, an app's actions) does not blink.
  ///
  /// `lost` when the agent did not get to answer (unreachable or 5xx);
  /// `unauthenticated` when the session is gone (`401`).
  async refresh(id: string): Promise<'lost' | 'unauthenticated' | void> {
    const entry = servers.list.find((s) => s.id === id)
    if (!entry?.token) return 'unauthenticated'
    try {
      this.byServer[id] = await getCapabilitiesFor(entry)
    } catch (e) {
      // Keeps any cached value (or undefined on first fetch) so callers can retry.
      const status = (e as { status?: number } | null)?.status
      if (status === 401) return 'unauthenticated'
      if (status === undefined || status >= 500) return 'lost'
    }
  }

  /// Drops a cached entry, e.g. after logout/URL change invalidates it
  clear(id: string) {
    delete this.byServer[id]
  }
}

export const capabilitiesStore = new CapabilitiesStore()
