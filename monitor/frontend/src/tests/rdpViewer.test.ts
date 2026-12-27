import { beforeEach, describe, expect, it, vi } from 'vitest'
import { render, waitFor } from '@testing-library/svelte'
import RdpViewer from '../desk/apps/remote_desktop/RdpViewer.svelte'
import type { Desktop } from '../types'

type CredentialsFn = (requirement: string) => unknown

const mocks = vi.hoisted(() => ({
  init: vi.fn<(level: string) => Promise<void>>(),
  credentialsCallback: vi.fn<(cb: CredentialsFn) => { kind: string; cb: CredentialsFn }>(),
  Backend: { marker: 'rdp-backend' },
}))

vi.mock('@devolutions/iron-remote-desktop', () => ({}))
vi.mock('@devolutions/iron-remote-desktop-rdp', () => ({
  Backend: mocks.Backend,
  init: mocks.init,
  credentialsCallback: mocks.credentialsCallback,
}))

function createInteraction() {
  const builder = {
    withDestination: vi.fn().mockReturnThis(),
    withProxyAddress: vi.fn().mockReturnThis(),
    withAuthToken: vi.fn().mockReturnThis(),
    withExtension: vi.fn().mockReturnThis(),
    withUsername: vi.fn().mockReturnThis(),
    withPassword: vi.fn().mockReturnThis(),
    withServerDomain: vi.fn().mockReturnThis(),
    build: vi.fn(() => ({ built: true })),
  }
  const sessionRun = vi.fn(() => new Promise<void>(() => {}))
  const ui = {
    configBuilder: vi.fn(() => builder),
    connect: vi.fn().mockResolvedValue({ run: sessionRun }),
    shutdown: vi.fn(),
    setEnableClipboard: vi.fn(),
  }
  return { builder, ui }
}

const baseTarget: Desktop = {
  id: 'rdp-1',
  name: 'winbox',
  protocol: 'rdp',
  host: '10.0.0.8',
  port: 3389,
  username: 'alice',
  domain: 'CORP',
  view_only: false,
  shared: false,
}

describe('RdpViewer', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    mocks.init.mockResolvedValue(undefined)
    mocks.credentialsCallback.mockImplementation((cb) => ({ kind: 'credentials_callback', cb }))
  })

  it('passes credentials through credentialsCallback instead of deprecated builder setters', async () => {
    const { builder, ui } = createInteraction()
    const { container, unmount } = render(RdpViewer, {
      props: {
        endpoint: {
          proxyUrl: 'wss://monitor.example/api/v1/rdp/ws',
          ticket: vi.fn().mockResolvedValue('ticket-1'),
        },
        target: baseTarget,
        password: ' secret ',
        onend: vi.fn(),
      },
    })

    await waitFor(() => {
      expect(container.querySelector('iron-remote-desktop')).not.toBeNull()
    })
    const element = container.querySelector('iron-remote-desktop')!
    element.dispatchEvent(new CustomEvent('ready', { detail: { irgUserInteraction: ui } }))

    await waitFor(() => {
      expect(ui.connect).toHaveBeenCalledWith({ built: true })
    })

    expect(builder.withDestination).toHaveBeenCalledWith('10.0.0.8:3389')
    expect(builder.withProxyAddress).toHaveBeenCalledWith('wss://monitor.example/api/v1/rdp/ws')
    expect(builder.withAuthToken).toHaveBeenCalledWith('ticket-1')
    expect(builder.withUsername).not.toHaveBeenCalled()
    expect(builder.withPassword).not.toHaveBeenCalled()
    expect(builder.withServerDomain).not.toHaveBeenCalled()
    expect(mocks.credentialsCallback).toHaveBeenCalledTimes(1)
    const ext = mocks.credentialsCallback.mock.results[0].value
    expect(builder.withExtension).toHaveBeenCalledWith(ext)

    const cb = mocks.credentialsCallback.mock.calls[0][0]
    expect(cb('username-and-password')).toEqual({
      username: 'alice',
      password: ' secret ',
      domain: 'CORP',
    })

    unmount()
    await expect(cb('username-and-password')).rejects.toThrow('session ended')
  })

  it.each([true, false])('sends no input on a view-only route: %s', async (viewOnly) => {
    const { ui } = createInteraction()
    const { container } = render(RdpViewer, {
      props: {
        endpoint: { proxyUrl: 'wss://monitor.example/api/v1/rdp/ws', ticket: vi.fn().mockResolvedValue('ticket-3') },
        target: { ...baseTarget, view_only: viewOnly },
        password: 'pw',
        onend: vi.fn(),
      },
    })
    await waitFor(() => expect(container.querySelector('iron-remote-desktop')).not.toBeNull())
    const element = container.querySelector('iron-remote-desktop')!
    // jsdom does not reflect it as an attribute.
    expect(element.parentElement!.inert).toBe(viewOnly)

    element.dispatchEvent(new CustomEvent('ready', { detail: { irgUserInteraction: ui } }))
    await waitFor(() => expect(ui.connect).toHaveBeenCalled())
    // Before the session starts, or it has no say.
    if (viewOnly) {
      expect(ui.setEnableClipboard).toHaveBeenCalledWith(false)
      expect(ui.setEnableClipboard.mock.invocationCallOrder[0]).toBeLessThan(ui.connect.mock.invocationCallOrder[0])
    } else {
      expect(ui.setEnableClipboard).not.toHaveBeenCalled()
    }
  })

  it.each([null, ''])('omits domain when the route has %j', async (domain) => {
    const { ui } = createInteraction()
    const { container } = render(RdpViewer, {
      props: {
        endpoint: {
          proxyUrl: 'wss://monitor.example/api/v1/rdp/ws',
          ticket: vi.fn().mockResolvedValue('ticket-2'),
        },
        target: { ...baseTarget, domain },
        password: 'pw',
        onend: vi.fn(),
      },
    })

    await waitFor(() => {
      expect(container.querySelector('iron-remote-desktop')).not.toBeNull()
    })
    container
      .querySelector('iron-remote-desktop')!
      .dispatchEvent(new CustomEvent('ready', { detail: { irgUserInteraction: ui } }))

    await waitFor(() => {
      expect(ui.connect).toHaveBeenCalledWith({ built: true })
    })

    const cb = mocks.credentialsCallback.mock.calls[0][0]
    const creds = cb('username-and-password')
    expect(creds).toEqual({ username: 'alice', password: 'pw' })
    expect(creds).not.toHaveProperty('domain')
  })
})
