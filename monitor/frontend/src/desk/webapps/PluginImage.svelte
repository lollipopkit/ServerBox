<script lang="ts">
  /// Safe image renderer for `UiNode::Image` and `ListTile.leadingImage`.
  /// Always renders via `<img>` (never `{@html}`) with `referrerpolicy="no-referrer"`,
  /// enforcing URI scheme allowlists, SVG sanitization, and `network` permission gating.
  import type { Snippet } from 'svelte'
  import { untrack } from 'svelte'
  import { resolveSafeImageSrc, type UiImageFit } from './uiNode'

  interface Props {
    src: string | null | undefined
    alt?: string
    width?: number | null
    height?: number | null
    fit?: UiImageFit | null
    radius?: number | null
    allowNetwork?: boolean
    resolveAsset?: (relPath: string) => Promise<string | null>
    compact?: boolean
    fallback?: Snippet
  }

  let {
    src,
    alt = '',
    width = null,
    height = null,
    fit = 'contain',
    radius = null,
    allowNetwork = false,
    resolveAsset,
    compact = false,
    fallback,
  }: Props = $props()

  let resolvedUrl = $state<string | null>(null)
  let loadFailed = $state(false)
  let reqSeq = 0

  let parsed = $derived(resolveSafeImageSrc(src, allowNetwork))

  $effect(() => {
    const p = parsed
    const resolver = resolveAsset
    const seq = ++reqSeq
    loadFailed = false
    if (!p) {
      resolvedUrl = null
      return
    }
    if (p.kind === 'direct') {
      resolvedUrl = p.url
      return
    }
    if (!resolver) {
      resolvedUrl = null
      return
    }
    resolvedUrl = null
    untrack(() => {
      void resolver(p.relPath)
        .then((url) => {
          if (seq === reqSeq) resolvedUrl = url
        })
        .catch(() => {
          if (seq === reqSeq) {
            resolvedUrl = null
            loadFailed = true
          }
        })
    })
    return () => {
      reqSeq += 1
    }
  })

  let objectFit = $derived(
    fit === 'cover'
      ? 'cover'
      : fit === 'fill'
        ? 'fill'
        : fit === 'scaleDown'
          ? 'scale-down'
          : 'contain',
  )
</script>

{#if resolvedUrl && !loadFailed}
  <img
    class="r-img"
    class:r-img-compact={compact}
    src={resolvedUrl}
    {alt}
    referrerpolicy="no-referrer"
    loading="lazy"
    style:width={width != null ? `${Math.max(1, Math.min(2048, width))}px` : undefined}
    style:height={height != null ? `${Math.max(1, Math.min(2048, height))}px` : undefined}
    style:object-fit={objectFit}
    style:border-radius={radius != null ? `${Math.max(0, Math.min(256, radius))}px` : undefined}
    onerror={() => {
      loadFailed = true
    }}
  />
{:else if fallback}
  {@render fallback()}
{/if}

<style>
  .r-img {
    display: block;
    max-width: 100%;
  }
  .r-img-compact {
    flex-shrink: 0;
  }
</style>
