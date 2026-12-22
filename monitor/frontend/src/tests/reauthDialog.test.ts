import { get } from 'svelte/store'
import { describe, it, expect, vi } from 'vitest'
import { render, screen, fireEvent } from '@testing-library/svelte'
import '@testing-library/jest-dom/vitest'
import ReauthDialog from '../components/ReauthDialog.svelte'
import { LL } from '../i18n/i18n-svelte'

const ll = get(LL)

describe('ReauthDialog', () => {
  const field = () => screen.getByLabelText(ll.currentPassword()) as HTMLInputElement

  it.each([
    ['Cancel', () => fireEvent.click(screen.getByRole('button', { name: ll.cancel() }))],
    ['Escape', () => fireEvent.keyDown(document.body, { key: 'Escape' })],
  ])('forgets the typed password when dismissed with %s', async (_, dismiss) => {
    const onclose = vi.fn()
    render(ReauthDialog, { open: true, onconfirm: vi.fn(), onclose })
    await fireEvent.input(field(), { target: { value: 'hunter2' } })
    expect(field().value).toBe('hunter2')

    await dismiss()
    expect(onclose).toHaveBeenCalledOnce()
    // Still drawn, since the test owns `open`: the field shows what is kept
    expect(field().value).toBe('')
  })

  it('leaves the next prompt alone when a request outlives its dialog', async () => {
    const onclose = vi.fn()
    let finish!: () => void
    const onconfirm = vi.fn(() => new Promise<void>((r) => (finish = r)))
    const { rerender } = render(ReauthDialog, { open: true, onconfirm, onclose })
    await fireEvent.input(field(), { target: { value: 'hunter2' } })
    await fireEvent.click(screen.getByRole('button', { name: ll.confirm() }))
    expect(onconfirm).toHaveBeenCalledOnce()

    // Dismissed while the request is in flight, then opened for another change
    await fireEvent.click(screen.getByRole('button', { name: ll.cancel() }))
    await rerender({ open: false, onconfirm, onclose })
    await rerender({ open: true, onconfirm, onclose })
    await fireEvent.input(field(), { target: { value: 'second' } })
    onclose.mockClear()

    finish()
    await new Promise((r) => setTimeout(r, 0))
    expect(onclose).not.toHaveBeenCalled()
    expect(field().value).toBe('second')
    expect(screen.getByRole('button', { name: ll.confirm() })).toBeEnabled()
  })

  it('wipes password and ignores stale errors when closed externally', async () => {
    const onclose = vi.fn()
    let fail!: (e: Error) => void
    const onconfirm = vi.fn(() => new Promise<void>((_, r) => (fail = r)))
    const { rerender } = render(ReauthDialog, { open: true, onconfirm, onclose })
    await fireEvent.input(field(), { target: { value: 'hunter2' } })
    await fireEvent.click(screen.getByRole('button', { name: ll.confirm() }))

    // Parent closes the dialog (e.g. server switch) before the request rejects.
    await rerender({ open: false, onconfirm, onclose })
    fail(new Error('stale failure'))
    await new Promise((r) => setTimeout(r, 0))

    await rerender({ open: true, onconfirm, onclose })
    expect(field().value).toBe('')
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it('invalidates a pending submission on external close before reopening', async () => {
    const onclose = vi.fn()
    let finish!: () => void
    const onconfirm = vi.fn(() => new Promise<void>((r) => (finish = r)))
    const { rerender } = render(ReauthDialog, { open: true, onconfirm, onclose })
    await fireEvent.input(field(), { target: { value: 'hunter2' } })
    await fireEvent.click(screen.getByRole('button', { name: ll.confirm() }))

    // External close bumps generation immediately, so resolving while closed
    // must not invoke onclose.
    await rerender({ open: false, onconfirm, onclose })
    finish()
    await new Promise((r) => setTimeout(r, 0))
    expect(onclose).not.toHaveBeenCalled()
  })
})
