import { get } from 'svelte/store'
import { LL } from '../i18n/i18n-svelte'

/// An installed app that did not let something be done (`sbm:app/guards`).
type Objection = {
  id: string
  title: string
  /// Empty when it gave none; null when it did not answer.
  reason: string | null
}

/// Who refused and why, a line for each, from the body of a `guarded` answer.
export function guardedText(body: Record<string, unknown>): string {
  const ll = get(LL)
  const objections = (body.objections ?? []) as Objection[]
  return objections
    .map(({ title: app, reason }) =>
      reason === null ? ll.appGuardSilent({ app }) : reason ? ll.appGuardRefusedWhy({ app, reason }) : ll.appGuardRefused({ app }),
    )
    .join('\n')
}
