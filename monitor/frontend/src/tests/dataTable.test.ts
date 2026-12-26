import { render } from '@testing-library/svelte'
import { afterEach, describe, expect, it, vi } from 'vitest'
import DataTable from '../desk/lk/DataTable.svelte'

/// Where a row and the room after the rows are, 20 px a row; jsdom lays
/// nothing out.
function layout(scrolled: number) {
  const box = (top: number, height: number) => ({ top, height, bottom: top + height }) as DOMRect
  vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (this: HTMLElement) {
    if (this.matches('.lk-table__body')) return box(-scrolled, 20 * 5000)
    if (this.getAttribute('aria-hidden') === 'true') return box(20 * this.parentElement!.querySelectorAll('.lk-table__row').length - scrolled, 0)
    return box(0, 20)
  })
}

describe('a table of thousands of rows', () => {
  afterEach(() => void vi.restoreAllMocks())
  const rows = Array.from({ length: 5000 }, (_, i) => ({ name: `f${i}` }))
  const props = { columns: [{ key: 'name', label: 'Name' }], rows, rowKey: 'name' as const }
  const drawn = (el: HTMLElement) => el.querySelectorAll('.lk-table__row').length

  it('draws what is near the screen, and the rest as it is scrolled to', async () => {
    layout(0)
    const { container, rerender } = render(DataTable, { props })
    expect(drawn(container)).toBe(200)
    expect(container.querySelector('[role=grid]')?.getAttribute('aria-rowcount')).toBe('5000')

    layout(60_000)
    window.dispatchEvent(new Event('scroll'))
    await vi.waitFor(() => expect(drawn(container)).toBeGreaterThan(3000))
    expect(drawn(container)).toBeLessThan(3400)

    // A short list, and a long one after it, which starts over.
    layout(0)
    await rerender({ ...props, rows: rows.slice(0, 10) })
    expect(drawn(container)).toBe(10)
    await rerender(props)
    expect(drawn(container)).toBe(200)
  })

  it('does not mount all rows when the container is hidden or unlaid out', () => {
    const { container } = render(DataTable, { props })
    expect(drawn(container)).toBe(200)
  })
})
