import { describe, it, expect, vi } from 'vitest'
import { render, screen, fireEvent } from '@testing-library/svelte'
import '@testing-library/jest-dom/vitest'
import DialogHarness from './fixtures/DialogHarness.svelte'
import LineChart from '../components/LineChart.svelte'
import { persistLocale } from '../i18n/init'

describe('the desk Dialog', () => {
  it('focuses the dialog, keeps Tab inside and gives focus back on Escape', async () => {
    const onclose = vi.fn()
    render(DialogHarness, { onclose })
    const opener = screen.getByRole('button', { name: 'Open' })
    opener.focus()
    await fireEvent.click(opener)

    const dialog = screen.getByRole('dialog', { name: 'Dialog' })
    const first = screen.getByLabelText('First')
    const inner = screen.getByRole('button', { name: 'Inner' })
    // Not the first control: it may be an action that runs on Enter
    expect(dialog).toHaveFocus()

    await fireEvent.keyDown(dialog, { key: 'Tab', shiftKey: true })
    expect(inner).toHaveFocus()
    await fireEvent.keyDown(inner, { key: 'Tab' })
    expect(first).toHaveFocus()

    await fireEvent.keyDown(first, { key: 'Escape' })
    expect(onclose).toHaveBeenCalledOnce()
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
    expect(opener).toHaveFocus()
  })

  it('focuses what the content marks with data-autofocus', async () => {
    render(DialogHarness, { autofocusSecond: true })
    await fireEvent.click(screen.getByRole('button', { name: 'Open' }))
    expect(screen.getByLabelText('Second')).toHaveFocus()
  })

  it('still answers Escape and Tab once focus fell out of the dialog', async () => {
    const onclose = vi.fn()
    render(DialogHarness, { onclose })
    await fireEvent.click(screen.getByRole('button', { name: 'Open' }))
    ;(document.activeElement as HTMLElement).blur()
    await fireEvent.keyDown(document.body, { key: 'Tab' })
    expect(screen.getByLabelText('First')).toHaveFocus()

    ;(document.activeElement as HTMLElement).blur()
    await fireEvent.keyDown(document.body, { key: 'Escape' })
    expect(onclose).toHaveBeenCalledOnce()
  })

  it('pulls focus back from what it covers', async () => {
    render(DialogHarness)
    await fireEvent.click(screen.getByRole('button', { name: 'Open' }))
    screen.getByRole('button', { name: 'Behind' }).focus()
    expect(screen.getByRole('dialog', { name: 'Dialog' })).toHaveFocus()
  })

  it('closes only the innermost dialog on Escape', async () => {
    const onclose = vi.fn()
    const oninnerclose = vi.fn()
    render(DialogHarness, { onclose, oninnerclose })
    await fireEvent.click(screen.getByRole('button', { name: 'Open' }))
    await fireEvent.click(screen.getByRole('button', { name: 'Inner' }))
    expect(screen.getByRole('dialog', { name: 'Inner dialog' })).toHaveFocus()

    await fireEvent.keyDown(document.body, { key: 'Escape' })
    expect(oninnerclose).toHaveBeenCalledOnce()
    expect(onclose).not.toHaveBeenCalled()
    expect(screen.getByRole('dialog', { name: 'Dialog' })).toBeInTheDocument()
  })

  it('keeps focus on a successor dialog when handing off synchronously', async () => {
    render(DialogHarness, { showHandoff: true })
    const opener = screen.getByRole('button', { name: 'Open' })
    opener.focus()
    await fireEvent.click(opener)

    const handoff = screen.getByRole('button', { name: 'Handoff' })
    handoff.focus()
    await fireEvent.click(handoff)
    expect(screen.queryByRole('dialog', { name: 'Dialog' })).not.toBeInTheDocument()
    const successor = screen.getByRole('dialog', { name: 'Successor dialog' })
    expect(successor).toHaveFocus()

    await fireEvent.keyDown(successor, { key: 'Escape' })
    expect(screen.queryByRole('dialog', { name: 'Successor dialog' })).not.toBeInTheDocument()
    expect(opener).toHaveFocus()
  })

  it('hands off opener across the dialog stack when a successor mounts before predecessor cleanup', async () => {
    render(DialogHarness, { showHandoff: true })
    const opener = screen.getByRole('button', { name: 'Open' })
    opener.focus()
    await fireEvent.click(opener)

    // Pre-declared successor dialog mounts and focuses before predecessor cleanup runs.
    const handoffPrior = screen.getByRole('button', { name: 'Handoff prior' })
    handoffPrior.focus()
    await fireEvent.click(handoffPrior)
    expect(screen.queryByRole('dialog', { name: 'Dialog' })).not.toBeInTheDocument()
    const prior = screen.getByRole('dialog', { name: 'Prior successor dialog' })
    expect(prior).toHaveFocus()

    await fireEvent.keyDown(prior, { key: 'Escape' })
    expect(screen.queryByRole('dialog', { name: 'Prior successor dialog' })).not.toBeInTheDocument()
    expect(opener).toHaveFocus()

    // Overlapping lifecycle: successor opens while predecessor is still on the
    // stack, then predecessor closes before successor does.
    await fireEvent.click(opener)
    const openPrior = screen.getByRole('button', { name: 'Open prior' })
    openPrior.focus()
    await fireEvent.click(openPrior)
    const overlapping = screen.getByRole('dialog', { name: 'Prior successor dialog' })
    expect(overlapping).toHaveFocus()

    await fireEvent.click(screen.getByRole('button', { name: 'Close outer' }))
    expect(screen.queryByRole('dialog', { name: 'Dialog' })).not.toBeInTheDocument()
    expect(overlapping).toHaveFocus()

    await fireEvent.keyDown(overlapping, { key: 'Escape' })
    expect(screen.queryByRole('dialog', { name: 'Prior successor dialog' })).not.toBeInTheDocument()
    expect(opener).toHaveFocus()
  })
})

describe('LineChart', () => {
  // jsdom has none; bind:clientWidth needs one
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  )

  const props = {
    title: 'Usage',
    labels: ['2026-10-17T10:00:00Z', '2026-10-17T10:01:00Z', '2026-10-17T10:02:00Z'],
    series: [{ label: 'CPU', color: '#000', values: [10, null, 30] }],
    format: (v: number) => `${v}%`,
  }

  it('steps through the points from the keyboard', async () => {
    render(LineChart, props)
    const slider = screen.getByRole('slider', { name: 'Usage' })
    expect(slider).toHaveAttribute('aria-valuenow', '2')
    expect(slider.getAttribute('aria-valuetext')).toContain('CPU: 30%')

    await fireEvent.keyDown(slider, { key: 'ArrowLeft' })
    expect(slider).toHaveAttribute('aria-valuenow', '1')
    expect(slider.getAttribute('aria-valuetext')).toContain('CPU: --')

    await fireEvent.keyDown(slider, { key: 'Home' })
    expect(slider).toHaveAttribute('aria-valuenow', '0')
    expect(slider.getAttribute('aria-valuetext')).toContain('CPU: 10%')
  })

  it.each([
    ['narrower than the viewBox', 160],
    ['wider than the viewBox', 640],
  ])('picks the hovered point when the chart is drawn %s', async (_, width) => {
    render(LineChart, props)
    const svg = document.querySelector('svg')!
    svg.getBoundingClientRect = () =>
      ({ left: 0, top: 0, width, height: 220, right: width, bottom: 220, x: 0, y: 0, toJSON() {} }) as DOMRect
    // The middle point sits at viewBox x 46 + (320 - 46 - 8) / 2 = 179
    await fireEvent.pointerMove(svg, { clientX: (179 * width) / 320 })
    expect(screen.getByRole('slider', { name: 'Usage' })).toHaveAttribute('aria-valuenow', '1')
  })

  it('keeps the readout within the data when a refresh brings fewer points', async () => {
    const { rerender } = render(LineChart, props)
    const slider = screen.getByRole('slider', { name: 'Usage' })
    await fireEvent.keyDown(slider, { key: 'End' })
    expect(slider).toHaveAttribute('aria-valuenow', '2')

    await rerender({ ...props, labels: props.labels.slice(0, 2), series: [{ ...props.series[0], values: [10, 20] }] })
    expect(slider).toHaveAttribute('aria-valuenow', '1')
    expect(slider.getAttribute('aria-valuetext')).toContain('CPU: 20%')
    await fireEvent.keyDown(slider, { key: 'ArrowLeft' })
    expect(slider).toHaveAttribute('aria-valuenow', '0')
  })

  it('puts points where their times are, and draws nothing over time without any', async () => {
    const at = (minute: number) => new Date(Date.UTC(2026, 9, 17, 10, minute)).toISOString()
    // Stopped from 10:02 to 10:08.
    const labels = [0, 1, 2, 8, 9, 10].map(at)
    render(LineChart, { ...props, labels, series: [{ ...props.series[0], values: [1, 2, 3, 4, 5, 6] }] })
    const svg = document.querySelector('svg')!
    const lines = [...svg.querySelectorAll('polyline')].map((l) => l.getAttribute('points')!.split(' ').map((p) => Number(p.split(',')[0])))
    // 266 units from 46: a tenth of them a minute.
    expect(lines).toEqual([
      [46, 72.6, 99.2],
      [258.8, 285.4, 312],
    ])
    svg.getBoundingClientRect = () => ({ left: 0, top: 0, width: 320, height: 220 }) as DOMRect
    await fireEvent.pointerMove(svg, { clientX: 46 + 26.6 * 6 })
    expect(screen.getByRole('slider', { name: 'Usage' })).toHaveAttribute('aria-valuenow', '3')
  })

  it('lists every point in a table, built only once opened', async () => {
    const { container } = render(LineChart, props)
    expect(container.querySelector('table')).toBeNull()
    const details = container.querySelector('details')!
    details.open = true
    await fireEvent(details, new Event('toggle'))
    const table = screen.getByRole('table')
    expect(table.querySelectorAll('tbody tr')).toHaveLength(3)
    expect(table).toHaveTextContent('30%')
  })
})

describe('html lang', () => {
  it('follows the panel language', async () => {
    await persistLocale('de')
    expect(document.documentElement.lang).toBe('de')
    await persistLocale('en')
    expect(document.documentElement.lang).toBe('en')
  })
})
