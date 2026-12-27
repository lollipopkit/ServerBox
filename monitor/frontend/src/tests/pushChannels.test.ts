import { get } from 'svelte/store'
import { describe, it, expect, vi, beforeEach } from 'vitest'
import { render, screen, fireEvent, waitFor } from '@testing-library/svelte'
import '@testing-library/jest-dom/vitest'
import PushChannels from '../desk/apps/settings/PushChannels.svelte'
import { LL } from '../i18n/i18n-svelte'
import { api } from '../lib/api'
import { servers } from '../lib/servers.svelte'

vi.mock('../lib/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../lib/api')>()),
  api: { getPush: vi.fn(), updatePush: vi.fn(), testPush: vi.fn() },
}))

const ll = get(LL)
const mocked = vi.mocked(api)

const listed = {
  pushes: [
    {
      name: 'phone',
      push_type: 'bark',
      config: { key: null, server: 'https://api.day.app' },
      editable: true,
      from_index: 0,
    },
  ],
  push_rate: null,
  push_types: ['webhook', 'bark', 'smtp'],
  applies_on_restart: true,
}

beforeEach(() => {
  vi.clearAllMocks()
  servers.list = [{ id: 'local', url: '', token: 't' }]
  servers.currentId = 'local'
  mocked.getPush.mockResolvedValue(structuredClone(listed))
  mocked.updatePush.mockResolvedValue(structuredClone(listed))
})

describe('push channels', () => {
  it("offers the type's settings a channel does not have yet", async () => {
    render(PushChannels)
    expect(await screen.findByLabelText('subtitle')).toHaveValue('')
    expect(screen.getByLabelText('cipher_key')).toBeInTheDocument()
  })

  it('saves an offered setting only once it is filled in', async () => {
    render(PushChannels)
    await screen.findByLabelText('subtitle')
    await fireEvent.click(screen.getByRole('button', { name: (n) => n.includes(ll.save()) }))
    await waitFor(() => expect(mocked.updatePush).toHaveBeenCalledTimes(1))
    // Nothing offered and left alone reaches the agent, the off switches included.
    expect(mocked.updatePush.mock.calls[0][0].pushes[0].config).toEqual({
      key: null,
      server: 'https://api.day.app',
    })

    await fireEvent.input(screen.getByLabelText('subtitle'), { target: { value: 'on {{name}}' } })
    await fireEvent.click(screen.getByRole('button', { name: (n) => n.includes(ll.save()) }))
    await waitFor(() => expect(mocked.updatePush).toHaveBeenCalledTimes(2))
    expect(mocked.updatePush.mock.calls[1][0].pushes[0].config).toMatchObject({ subtitle: 'on {{name}}' })
  })

  it('leaves out a number that was typed and taken back', async () => {
    render(PushChannels)
    const badge = await screen.findByLabelText('badge')
    await fireEvent.input(badge, { target: { value: '3' } })
    await fireEvent.input(badge, { target: { value: '' } })
    await fireEvent.input(screen.getByLabelText('volume'), { target: { value: '5' } })
    await fireEvent.click(screen.getByRole('button', { name: (n) => n.includes(ll.save()) }))
    await waitFor(() => expect(mocked.updatePush).toHaveBeenCalledTimes(1))
    expect(mocked.updatePush.mock.calls[0][0].pushes[0].config).toEqual({ key: null, server: 'https://api.day.app', volume: 5 })
  })

  it('offers a webhook the headers and body it lost, and leaves them out while blank', async () => {
    const webhook = { ...listed, pushes: [{ name: 'hook', push_type: 'webhook', config: { url: 'https://h/' }, editable: true, from_index: 0 }] }
    mocked.getPush.mockResolvedValue(structuredClone(webhook))
    mocked.updatePush.mockResolvedValue(structuredClone(webhook))
    render(PushChannels)
    const body = await screen.findByLabelText('body_template')
    expect(screen.getByRole('button', { name: (n) => n.includes(ll.pushAddHeader()) })).toBeInTheDocument()
    const save = () => fireEvent.click(screen.getByRole('button', { name: (n) => n.includes(ll.save()) }))
    await save()
    await waitFor(() => expect(mocked.updatePush).toHaveBeenCalledTimes(1))
    expect(mocked.updatePush.mock.calls[0][0].pushes[0].config).toEqual({ url: 'https://h/' })

    await fireEvent.input(body, { target: { value: '{"text": "{{message}}"}' } })
    await save()
    await waitFor(() => expect(mocked.updatePush).toHaveBeenCalledTimes(2))
    expect(mocked.updatePush.mock.calls[1][0].pushes[0].config).toEqual({ url: 'https://h/', body_template: { text: '{{message}}' } })
  })

  it('keeps the lines of a message', async () => {
    const lines = { ...listed, pushes: [{ name: 'phone', push_type: 'bark', config: { body: '{{name}}\n{{message}}' }, editable: true, from_index: 0 }] }
    mocked.getPush.mockResolvedValue(structuredClone(lines))
    render(PushChannels)
    expect(await screen.findByLabelText('body')).toHaveValue('{{name}}\n{{message}}')
  })
})
