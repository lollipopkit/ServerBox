import { get } from 'svelte/store'
import { describe, it, expect, vi, beforeEach } from 'vitest'
import { render, screen, fireEvent, waitFor } from '@testing-library/svelte'
import '@testing-library/jest-dom/vitest'
import Snippets from '../desk/apps/snippets/SnippetsApp.svelte'
import { LL } from '../i18n/i18n-svelte'
import { api, ApiError } from '../lib/api'
import { servers } from '../lib/servers.svelte'
import type { Snippet } from '../types'

vi.mock('../lib/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../lib/api')>()),
  api: { getSnippets: vi.fn(), updateSnippets: vi.fn(), planSnippet: vi.fn() },
}))

// Run opens the terminal app; the window is what a rendered app alone has no
// context for, so the handle is a spy here.
const { open } = vi.hoisted(() => ({ open: vi.fn() }))
vi.mock('../desk/sys/window.svelte', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../desk/sys/window.svelte')>()),
  useWindow: () => ({ open }),
}))
const ll = get(LL)
const getSnippets = vi.mocked(api.getSnippets)
const updateSnippets = vi.mocked(api.updateSnippets)
const planSnippet = vi.mocked(api.planSnippet)

const disk: Snippet = { id: 'a', name: 'Disk', script: 'df -h', note: '', tags: ['ops'] }
const login: Snippet = { id: 'b', name: 'Login', script: 'ssh ${user}@${host}', note: '', tags: [] }

describe('Snippets page', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    open.mockReturnValue('term-1')
    getSnippets.mockResolvedValue({ snippets: [disk, login], revision: 'r1' })
  })

  it('offers no new one until the library was read, which a save replaces whole', async () => {
    getSnippets.mockRejectedValueOnce(new ApiError('down'))
    render(Snippets)
    expect(await screen.findByText('down')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: ll.snippetAdd() })).toBeNull()

    await fireEvent.click(screen.getByRole('button', { name: ll.refresh() }))
    expect(await screen.findByRole('button', { name: ll.snippetAdd() })).toBeInTheDocument()
  })

  it('runs a snippet by handing the agent’s steps to the terminal', async () => {
    const steps = [{ type: 'text' as const, text: 'df -h' }]
    planSnippet.mockResolvedValue({ steps })
    render(Snippets)

    await fireEvent.click(await screen.findByRole('button', { name: /Disk/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.snippetRun() }))

    // A terminal of its own, opened with the agent's steps to type.
    await waitFor(() =>
      expect(open).toHaveBeenCalledWith('serverbox.terminal', {
        newWindow: true,
        intent: { action: 'terminal.type', data: { name: 'Disk', steps } },
      }),
    )
    expect(planSnippet).toHaveBeenCalledWith('df -h')
  })

  it('queues nothing when no terminal window can be opened', async () => {
    planSnippet.mockResolvedValue({ steps: [{ type: 'text' as const, text: 'df -h' }] })
    open.mockReturnValue(null)
    render(Snippets)

    await fireEvent.click(await screen.findByRole('button', { name: /Disk/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.snippetRun() }))

    expect(await screen.findByText(ll.snippetNoTerminal(), { exact: false })).toBeInTheDocument()
  })

  it('drops a plan that answers after the server was switched', async () => {
    let answer!: (plan: { steps: [] }) => void
    planSnippet.mockReturnValue(new Promise((resolve) => (answer = resolve)))
    const current = vi.spyOn(servers, 'currentId', 'get').mockReturnValue('a')
    render(Snippets)

    await fireEvent.click(await screen.findByRole('button', { name: /Disk/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.snippetRun() }))
    current.mockReturnValue('b')
    answer({ steps: [] })

    await waitFor(() => expect(screen.getByRole('button', { name: ll.snippetRun() })).toBeEnabled())
    expect(open).not.toHaveBeenCalled()
    current.mockRestore()
  })

  it('says which value the panel cannot fill in, and queues nothing', async () => {
    planSnippet.mockRejectedValue(
      new ApiError('unanswerable', 400, undefined, { error: 'unanswerable', key: 'user' }),
    )
    render(Snippets)

    await fireEvent.click(await screen.findByRole('button', { name: /Login/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.snippetRun() }))

    expect(await screen.findByText(ll.snippetUnanswerable({ key: '${user}' }))).toBeInTheDocument()
    expect(open).not.toHaveBeenCalled()
  })

  it('removes a snippet by sending the library without it', async () => {
    updateSnippets.mockResolvedValue({ snippets: [login] })
    render(Snippets)

    await fireEvent.click(await screen.findByRole('button', { name: /Disk/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.snippetDelete() }))
    const confirm = screen.getAllByRole('button', { name: ll.snippetDelete() })
    await fireEvent.click(confirm[confirm.length - 1])

    await waitFor(() => expect(updateSnippets).toHaveBeenCalledWith([login], 'r1', expect.anything()))
  })

  it('keeps what another browser saved since the library was read', async () => {
    const added: Snippet = { id: 'c', name: 'Added', script: 'uptime', note: '', tags: [] }
    render(Snippets)
    await fireEvent.click(await screen.findByRole('button', { name: /Disk/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.snippetDelete() }))

    updateSnippets.mockRejectedValueOnce(new ApiError('changed', 409, 'changed_elsewhere'))
    getSnippets.mockResolvedValue({ snippets: [disk, login, added], revision: 'r2' })
    updateSnippets.mockResolvedValue({ snippets: [login, added], revision: 'r3' })
    const confirm = screen.getAllByRole('button', { name: ll.snippetDelete() })
    await fireEvent.click(confirm[confirm.length - 1])

    await waitFor(() => expect(updateSnippets).toHaveBeenLastCalledWith([login, added], 'r2', expect.anything()))
    expect(await screen.findByRole('button', { name: /Added/ })).toBeInTheDocument()
  })

  it('phrases a refused save in the viewer’s language', async () => {
    updateSnippets.mockRejectedValue(
      new ApiError('duplicateName', 400, undefined, { error: 'duplicateName', index: 1 }),
    )
    render(Snippets)

    await fireEvent.click(await screen.findByRole('button', { name: /Disk/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.snippetDelete() }))
    const confirm = screen.getAllByRole('button', { name: ll.snippetDelete() })
    await fireEvent.click(confirm[confirm.length - 1])

    expect(await screen.findByText(ll.snippetDuplicateName())).toBeInTheDocument()
  })
})
