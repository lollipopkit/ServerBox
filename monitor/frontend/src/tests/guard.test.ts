import { describe, it, expect, beforeAll } from 'vitest'
import { get } from 'svelte/store'
import { LL, setLocale } from '../i18n/i18n-svelte'
import { loadLocale } from '../i18n/i18n-util.sync'
import { ApiError, errorFromBody } from '../lib/api'
import { refusalText } from '../lib/container'
import { errorText } from '../lib/errorText'

beforeAll(() => {
  loadLocale('en')
  setLocale('en')
})

/// The agent's answer when an installed app does not let something be done
/// (`apps::guards::refused`).
const answer = (objections: unknown[]) => errorFromBody(409, { error: 'guarded', objections })

describe('a refusal by installed apps', () => {
  it('names each app with its reason, wherever it is shown', () => {
    const ll = get(LL)
    const e = answer([
      { id: 'acme.keep', title: 'Keep', reason: 'backup is running' },
      { id: 'acme.mute', title: 'Mute', reason: '' },
      { id: 'acme.gone', title: 'Gone', reason: null },
    ])
    expect(e).toBeInstanceOf(ApiError)
    expect(e.code).toBe('guarded')
    const text = [
      ll.appGuardRefusedWhy({ app: 'Keep', reason: 'backup is running' }),
      ll.appGuardRefused({ app: 'Mute' }),
      ll.appGuardSilent({ app: 'Gone' }),
    ].join('\n')
    expect(errorText(e)).toBe(text)
    expect(refusalText(e)).toBe(text)
  })
})
