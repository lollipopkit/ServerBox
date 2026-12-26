<script lang="ts">
  /// The room of a long list's items that are not drawn yet, after the ones
  /// that are. It has more of them drawn as it comes near the screen, by
  /// scrolling or by a jump, so a folder of ten thousand files opens as fast as
  /// one of two hundred and its scrollbar is still that of ten thousand.

  interface Props {
    /// How many there are, and how many are drawn.
    total: number
    shown: number
    /// Asks for this many to be drawn.
    ongrow: (shown: number) => void
  }

  const { total, shown, ongrow }: Props = $props()

  /// How far below the screen they are drawn ahead, in px, and how many at
  /// least at a time.
  const AHEAD = 1200
  const STEP = 200

  let el = $state<HTMLDivElement | null>(null)
  /// The height of those not drawn, by what the drawn ones take.
  let height = $state(0)

  function look() {
    const parent = el?.parentElement
    if (!el || !parent || shown <= 0) return
    const parentRect = parent.getBoundingClientRect()
    const top = el.getBoundingClientRect().top
    // Hidden or unlaid-out containers report zero height; skip to avoid
    // mounting every remaining row synchronously in a tight $effect loop.
    if (parentRect.height <= 0) return
    // Screen px on both sides; the window may be zoomed, the height is not.
    const each = (top - parentRect.top) / shown
    if (each <= 0) return
    const zoom = parent.offsetHeight ? parentRect.height / parent.offsetHeight : 1
    height = ((total - shown) * each) / (zoom || 1)
    const missing = window.innerHeight + AHEAD - top
    if (missing <= 0) return
    ongrow(Math.min(total, shown + Math.max(STEP, Math.ceil(missing / each))))
  }

  $effect(() => {
    void shown
    void total
    look()
  })

  $effect(() => {
    let frame = 0
    const later = () => {
      if (!frame) {
        frame = requestAnimationFrame(() => {
          frame = 0
          look()
        })
      }
    }
    // Whatever scrolls: the event does not bubble, but it is captured.
    window.addEventListener('scroll', later, { capture: true, passive: true })
    window.addEventListener('resize', later)
    return () => {
      cancelAnimationFrame(frame)
      window.removeEventListener('scroll', later, { capture: true })
      window.removeEventListener('resize', later)
    }
  })
</script>

<div bind:this={el} aria-hidden="true" style:height="{height}px" style:grid-column="1 / -1"></div>
