import { get } from 'svelte/store'
import { describe, it, expect, vi, beforeEach } from 'vitest'
import { render, screen, fireEvent, waitFor } from '@testing-library/svelte'
import '@testing-library/jest-dom/vitest'
import Desktop from '../desk/apps/remote_desktop/RemoteDesktopApp.svelte'
import { LL } from '../i18n/i18n-svelte'
import { api, ApiError } from '../lib/api'
import type { Desktop as Route } from '../types'

vi.mock('../lib/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../lib/api')>()),
  api: { getDesktops: vi.fn(), updateDesktops: vi.fn(), issueWsTicket: vi.fn() },
}))
const ll = get(LL)
const getDesktops = vi.mocked(api.getDesktops)
const updateDesktops = vi.mocked(api.updateDesktops)

const office: Route = {
  id: 'd1',
  name: 'office',
  protocol: 'vnc',
  host: '10.0.0.7',
  port: 5900,
  username: null,
  domain: null,
  view_only: true,
  shared: true,
}
const protocols = [{ id: 'vnc' as const, default_port: 5900 }]

describe('Desktop page', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    getDesktops.mockResolvedValue({ desktops: [office], protocols })
  })

  it('offers no new one until the set was read, which a save replaces whole', async () => {
    getDesktops.mockRejectedValueOnce(new ApiError('down'))
    render(Desktop)
    expect(await screen.findByText('down')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: ll.desktopAdd() })).toBeNull()

    await fireEvent.click(screen.getByRole('button', { name: ll.refresh() }))
    expect(await screen.findByRole('button', { name: ll.desktopAdd() })).toBeInTheDocument()
  })

  it('asks for the password only when a session is opened', async () => {
    render(Desktop)
    await fireEvent.click(await screen.findByRole('button', { name: /office/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.desktopConnect() }))
    expect(screen.getByLabelText(ll.desktopPassword(), { exact: false })).toHaveAttribute('type', 'password')
    expect(screen.getByText(ll.desktopPasswordNone())).toBeInTheDocument()
    expect(screen.getByRole('button', { name: ll.desktopConnect() })).toBeEnabled()
  })

  it('requires a password before connecting to an RDP route', async () => {
    const rdpRoute: Route = {
      id: 'd2',
      name: 'winbox',
      protocol: 'rdp',
      host: '10.0.0.8',
      port: 3389,
      username: 'alice',
      domain: 'CORP',
      view_only: false,
      shared: false,
    }
    getDesktops.mockResolvedValue({
      desktops: [rdpRoute],
      protocols: [{ id: 'rdp', default_port: 3389 }],
    })
    render(Desktop)
    await fireEvent.click(await screen.findByRole('button', { name: /winbox/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.desktopConnect() }))
    const input = screen.getByLabelText(ll.desktopPassword(), { exact: false })
    const connectBtn = screen.getByRole('button', { name: ll.desktopConnect() })
    expect(input).toBeRequired()
    expect(screen.queryByText(ll.desktopPasswordNone())).not.toBeInTheDocument()
    expect(connectBtn).toBeDisabled()
    const form = input.closest('form')!
    await fireEvent.submit(form)
    expect(api.issueWsTicket).not.toHaveBeenCalled()
    expect(input).toBeInTheDocument()
    await fireEvent.input(input, { target: { value: 's3cr3t' } })
    expect(connectBtn).toBeEnabled()
  })

  it('removes a route by sending the set without it', async () => {
    updateDesktops.mockResolvedValue({ desktops: [], protocols })
    render(Desktop)
    await fireEvent.click(await screen.findByRole('button', { name: /office/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.desktopDelete() }))
    const confirm = screen.getAllByRole('button', { name: ll.desktopDelete() })
    await fireEvent.click(confirm[confirm.length - 1])
    await waitFor(() => expect(updateDesktops).toHaveBeenCalledWith([], undefined, expect.anything()))
  })

  it('phrases a refused save in the viewer’s language', async () => {
    updateDesktops.mockRejectedValue(
      new ApiError('invalidHost', 400, undefined, { error: 'invalidHost', index: 0 }),
    )
    render(Desktop)
    await fireEvent.click(await screen.findByRole('button', { name: /office/ }))
    await fireEvent.click(screen.getByRole('button', { name: ll.desktopDelete() }))
    const confirm = screen.getAllByRole('button', { name: ll.desktopDelete() })
    await fireEvent.click(confirm[confirm.length - 1])
    expect(await screen.findByText(ll.desktopInvalidHost())).toBeInTheDocument()
  })
})
