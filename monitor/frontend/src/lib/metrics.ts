/// The machine's metrics for the views that draw them at the same time. The
/// answer is the whole of them, custom commands' output included, so the
/// menubar, which shows one figure, takes the one the Status app has just read.

import { api } from './api'
import { servers } from './servers.svelte'

type Metrics = Awaited<ReturnType<typeof api.getMetrics>>

let last: { server: string; at: number; metrics: Metrics } | null = null

/// Asks the agent, and keeps the answer for [recentMetrics].
export async function readMetrics(signal?: AbortSignal): Promise<Metrics> {
  const server = servers.currentId
  const metrics = await api.getMetrics(signal)
  last = { server, at: performance.now(), metrics }
  return metrics
}

/// What was read in the last [maxAgeMs], or else asks.
export function recentMetrics(maxAgeMs: number, signal?: AbortSignal): Promise<Metrics> {
  const known = last
  if (known && known.server === servers.currentId && performance.now() - known.at < maxAgeMs) return Promise.resolve(known.metrics)
  return readMetrics(signal)
}
