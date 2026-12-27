/// The new task's composer: what is on its way stays as it was sent.

import { get } from 'svelte/store'
import { expect, it, vi } from 'vitest'
import { fireEvent, render, screen } from '@testing-library/svelte'
import '@testing-library/jest-dom/vitest'
import { LL } from '../i18n/i18n-svelte'
import Composer from '../desk/agent/Composer.svelte'
import type { AgentStore } from '../desk/agent/agentStore.svelte'
import { Draft } from '../desk/agent/attachments.svelte'

globalThis.ResizeObserver ??= class {
  observe() {}
  unobserve() {}
  disconnect() {}
}

const ll = get(LL)

it('takes nothing more into a task that is being started', async () => {
  const draft = new Draft({ url: 'https://127.0.0.1:3770', token: 't', id: 's' } as never)
  let started = (_: unknown) => {}
  const store = {
    draft: () => draft,
    defaultMode: 'manual',
    bypassAllowed: false,
    choices: { models: [], thinkingLevels: [], model: null, thinkingLevel: null },
    startFlow: vi.fn(() => new Promise((resolve) => (started = resolve))),
  } as unknown as AgentStore
  const onstarted = vi.fn()
  render(Composer, { store, placeholder: 'p', disabled: false, focused: true, onfocuschange: vi.fn(), onstarted })
  const field = screen.getByLabelText(ll.deskAgentTaskLabel()) as HTMLTextAreaElement
  await fireEvent.input(field, { target: { value: 'first' } })
  await fireEvent.keyDown(field, { key: 'Enter' })
  expect(field.readOnly).toBe(true)
  // Neither thrown away, nor its uploads.
  await fireEvent.keyDown(field, { key: 'Escape' })
  expect(draft.text).toBe('first')

  started({ id: 'a' })
  await vi.waitFor(() => expect(onstarted).toHaveBeenCalled())
  expect(store.startFlow).toHaveBeenCalledTimes(1)
  expect(draft.text).toBe('')
  expect(field.readOnly).toBe(false)
})
