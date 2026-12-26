import type { Lifecycle } from 'serverbox-desk'
import { desk } from './desk'

let lifecycle = $state<Lifecycle>(desk.info.lifecycle)
desk.on('lifecycle', (l) => (lifecycle = l))

/// Serializes async view loads while preserving fresh post-mutation reads:
/// - `run(false)` (polling) coalesces with an in-flight load.
/// - `run(true)` (mutations / manual refresh) queues one trailing load after
///   the in-flight load finishes so the caller always observes post-mutation state.
export function createSerialLoader(fn: () => Promise<void>): { run: (fresh?: boolean) => Promise<void> } {
  let inFlight: Promise<void> | null = null
  let trailing: Promise<void> | null = null

  const start = (): Promise<void> => {
    const p = fn().finally(() => {
      if (inFlight === p) inFlight = null
    })
    inFlight = p
    return p
  }

  return {
    run(fresh = true): Promise<void> {
      if (!inFlight) return start()
      if (!fresh) return inFlight
      if (!trailing) {
        trailing = inFlight
          .catch(() => {})
          .then(() => {
            trailing = null
            return start()
          })
      }
      return trailing
    },
  }
}

/// Serial, visibility-aware polling for a desk app window.
///
/// Runs [tick] one at a time every [everyMs] only while [active] is true and
/// the window is on screen (`active` or `visible`), pausing in `background` and
/// `suspended`. When returning from a hidden state while still active, polls
/// immediately so the user does not stare at stale state for a full interval.
export function useVisiblePoll(active: () => boolean, tick: () => Promise<void>, everyMs: number): void {
  const interval = Number.isFinite(everyMs) && everyMs > 0 ? everyMs : 1000
  const visible = $derived(lifecycle === 'active' || lifecycle === 'visible')
  let wasHidden = false
  let running: Promise<void> | null = null

  $effect(() => {
    const isVisible = visible
    const isActive = active()
    if (!isVisible) {
      wasHidden = true
      return
    }
    if (!isActive) {
      wasHidden = false
      return
    }
    const immediate = wasHidden
    wasHidden = false
    let timer: ReturnType<typeof setTimeout> | undefined
    let done = false
    const schedule = (delay: number) => {
      timer = setTimeout(async () => {
        if (running) await running.catch(() => {})
        if (done) return
        const current = Promise.resolve()
          .then(() => tick())
          .catch(() => {})
          .finally(() => {
            if (running === current) running = null
          })
        running = current
        await current
        if (!done) schedule(interval)
      }, delay)
    }
    schedule(immediate ? 0 : interval)
    return () => {
      done = true
      if (timer !== undefined) clearTimeout(timer)
    }
  })
}
