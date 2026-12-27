import { parseTimestamp } from './format'

/// A step this many times the usual one is time nothing was recorded in.
const GAP = 3

/// Where a chart's points are: each at its own time, for samples are not
/// always evenly spread (the agent was stopped, the machine asleep).
export interface Timeline {
  /// From the first point (0) to the last (1).
  at: number[]
  /// Whether nothing was recorded between the point before and this one: a
  /// line drawn across would show readings there never were.
  gap: boolean[]
}

export function timeline(times: string[]): Timeline {
  const ms = times.map((t) => parseTimestamp(t).getTime())
  const first = ms[0]
  const span = (ms.at(-1) ?? 0) - first
  const steps = ms.slice(1).map((t, i) => t - ms[i])
  // Times that cannot be read or do not go on: one after another.
  if (!(span > 0) || steps.some((s) => !(s >= 0))) {
    const last = Math.max(1, times.length - 1)
    return { at: times.map((_, i) => i / last), gap: times.map(() => false) }
  }
  const usual = [...steps].sort((a, b) => a - b)[Math.floor(steps.length / 2)]
  return {
    at: ms.map((t) => (t - first) / span),
    gap: ms.map((_, i) => i > 0 && usual > 0 && steps[i - 1] > usual * GAP),
  }
}

/// The point nearest to [at] (0 to 1); null with no points.
export function nearest(line: Timeline, at: number): number | null {
  const points = line.at
  if (points.length === 0) return null
  let low = 0
  let high = points.length - 1
  while (low < high) {
    const mid = (low + high) >> 1
    if (points[mid] < at) low = mid + 1
    else high = mid
  }
  return low > 0 && at - points[low - 1] <= points[low] - at ? low - 1 : low
}

/// [values] as runs to draw a line through, each the indexes of its points:
/// broken at a missing value and at a gap.
export function runs(line: Timeline, values: (number | null)[]): number[][] {
  const result: number[][] = []
  let run: number[] = []
  const end = () => {
    if (run.length > 0) result.push(run)
    run = []
  }
  values.forEach((v, i) => {
    if (v === null || line.gap[i]) end()
    if (v !== null) run.push(i)
  })
  end()
  return result
}
