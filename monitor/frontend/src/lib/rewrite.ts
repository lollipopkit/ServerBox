/// Saving a list the agent keeps whole (`monitor/src/api/revision.rs`).

/// The agent's code for a write made from a list another one replaced since.
export const CHANGED_ELSEWHERE = 'changed_elsewhere'

export function changedElsewhere(e: unknown): boolean {
  return e instanceof Error && (e as { code?: unknown }).code === CHANGED_ELSEWHERE
}

/// The query that names the list a write was made from. None for an agent from
/// before revisions, which takes every write.
export function madeFrom(revision: string | undefined): string {
  return revision ? `?revision=${encodeURIComponent(revision)}` : ''
}

/// Saves with [write], which makes one change in the list it is given: in the
/// one on screen, or, where another browser has replaced that since it was
/// read, in what [read] answers now. What the other one saved stays.
/// If [onrefresh] is provided, it receives the freshly read value before the
/// retry write so callers keep their view synced even if the retry fails.
export async function rewrite<V, R>(
  held: V,
  read: () => Promise<V>,
  write: (now: V) => Promise<R>,
  onrefresh?: (latest: V) => void,
): Promise<R> {
  try {
    return await write(held)
  } catch (e) {
    if (!changedElsewhere(e)) throw e
  }
  const latest = await read()
  onrefresh?.(latest)
  return write(latest)
}
