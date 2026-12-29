<script lang="ts">
  /// Svelte 5 reactive plugin container: maps `UiSpec` directly onto Svelte 5
  /// fine-grained `$state` proxy mutations + `$derived.by` DAG, modal sheets,
  /// confirm prompts, sub-page navigation, toast notifications, and single-flight polling.
  import { onDestroy, onMount, untrack } from 'svelte'
  import Button from '../lk/Button.svelte'
  import Card from '../lk/Card.svelte'
  import ReactivePluginNode from './ReactivePluginNode.svelte'
  import {
    MAX_STORE_KEYS,
    collectImageSrcKeys,
    createNullRecord,
    evalDerivedMap,
    getOwn,
    interpolateTemplate,
    isSafeKey,
    type UiActionResult,
    type UiActionSpec,
    type UiConfirmSpec,
    type UiEffect,
    type UiSpec,
    type UiTone,
  } from './uiNode'

  interface Props {
    spec: UiSpec
    allowNetwork?: boolean
    resolveAsset?: (relPath: string) => Promise<string | null>
    /// Whether it can be seen: nothing is polled for a hidden window.
    visible?: boolean
    onaction: (
      actionId: string,
      payload: Record<string, unknown>,
      isPoll: boolean,
    ) => Promise<UiActionResult>
    onrunjob?: (method: string, args: Record<string, unknown>, title?: string) => Promise<void>
    onopendeps?: (tools: string[]) => void
  }

  let { spec, allowNetwork = false, resolveAsset, visible = true, onaction, onrunjob, onopendeps }: Props = $props()

  let store = $state<Record<string, unknown>>({})
  let computed = $derived.by(() => evalDerivedMap(spec.derived, store))

  let activeSheetId = $state<string | null>(null)
  let pageStack = $state<string[]>([])
  let pendingConfirm = $state<{
    confirm: UiConfirmSpec
    resolve: (ok: boolean) => void
  } | null>(null)
  let toast = $state<{ message: string; tone: UiTone } | null>(null)
  let inFlightUser = $state(0)
  let pollInFlight = false
  let userBusy = $derived(inFlightUser > 0)

  let actionSeq = 0
  let destroyed = false
  let pollTimer: ReturnType<typeof setInterval> | null = null
  let toastTimer: ReturnType<typeof setTimeout> | null = null
  let lastSpecRef: UiSpec | null = null

  /// Mounts or hot-reloads `spec` using `untrack` so property mutations inside
  /// `store` never re-trigger this effect.
  $effect(() => {
    const incoming = spec
    if (incoming === lastSpecRef) return
    const prevSpec = lastSpecRef
    lastSpecRef = incoming
    untrack(() => {
      if (!prevSpec) {
        const next: Record<string, unknown> = {}
        let count = 0
        for (const [k, v] of Object.entries(incoming.initialState)) {
          if (!isSafeKey(k)) continue
          if (count >= MAX_STORE_KEYS) break
          next[k] = v
          count += 1
        }
        store = next
      } else {
        const imageSrcKeys = collectImageSrcKeys(incoming)
        let count = Object.keys(store).length
        for (const [k, v] of Object.entries(incoming.initialState)) {
          if (!isSafeKey(k)) continue
          if (!Object.hasOwn(store, k)) {
            if (count < MAX_STORE_KEYS) {
              store[k] = v
              count += 1
            }
          } else if (
            imageSrcKeys.has(k) &&
            Object.hasOwn(prevSpec.initialState, k) &&
            store[k] === getOwn(prevSpec.initialState, k)
          ) {
            store[k] = v
          }
        }
      }
      setupPoll(incoming)
    })
  })

  export function refresh(): Promise<void> {
    const action = spec.refreshAction ?? spec.initAction
    if (!action) return Promise.resolve()
    return runRemote(action, {}, false, 0)
  }

  /// Applies host-supplied initial/navigation state (e.g. Spotlight query) to
  /// matching keys declared in `spec.initialState` without subscribing the
  /// caller's `$effect` to editable store keys.
  export function applyState(patch: Record<string, unknown>) {
    const current = store
    untrack(() => {
      let count = Object.keys(current).length
      for (const [k, v] of Object.entries(patch)) {
        if (!isSafeKey(k)) continue
        const hasKey = Object.hasOwn(current, k)
        if (Object.hasOwn(spec.initialState, k) && (hasKey || count < MAX_STORE_KEYS)) {
          current[k] = v
          if (!hasKey) count += 1
        }
      }
    })
  }

  /// Clears `obscure: true` input bindings in the local store (e.g. when a
  /// user cancels a sudo retry dialog so passphrases do not linger in memory).
  /// When [onlyKeys] is passed, restricts clearing to bindings in that list.
  export function clearSecretFields(onlyKeys?: string[]) {
    const keys: string[] = []
    const visit = (node: unknown) => {
      if (!node || typeof node !== 'object') return
      const rec = node as Record<string, unknown>
      if (rec.type === 'input' && rec.obscure === true && typeof rec.bind === 'string' && isSafeKey(rec.bind)) {
        if (!keys.includes(rec.bind)) keys.push(rec.bind)
      }
      for (const value of Object.values(rec)) {
        if (Array.isArray(value)) {
          for (const item of value) visit(item)
        } else if (value && typeof value === 'object') {
          visit(value)
        }
      }
    }
    visit(spec.root)
    visit(spec.pages)
    visit(spec.sheets)
    const targets = onlyKeys ? keys.filter((k) => onlyKeys.includes(k)) : keys
    if (targets.length === 0) return
    untrack(() => {
      for (const k of targets) {
        if (Object.hasOwn(store, k)) store[k] = ''
      }
    })
  }

  function clearPoll() {
    if (pollTimer) {
      clearInterval(pollTimer)
      pollTimer = null
    }
  }

  function setupPoll(s: UiSpec) {
    clearPoll()
    if (destroyed || !s.poll || !s.poll.action || !visible) return
    if (typeof document !== 'undefined' && document.hidden) return
    if (!Number.isFinite(s.poll.intervalMs) || s.poll.intervalMs <= 0) return
    const ms = Math.max(1000, Math.min(3_600_000, s.poll.intervalMs))
    pollTimer = setInterval(() => {
      if (destroyed || pollInFlight || inFlightUser > 0) return
      if (typeof document !== 'undefined' && document.hidden) return
      void runRemote(s.poll!.action, {}, true, 0)
    }, ms)
  }

  let wasVisible = untrack(() => visible)
  $effect(() => {
    if (visible === wasVisible) return
    wasVisible = visible
    untrack(() => {
      if (!visible) return clearPoll()
      setupPoll(spec)
      // What it shows is from when it was hidden.
      if (pollTimer && !pollInFlight && inFlightUser === 0) void runRemote(spec.poll!.action, {}, true, 0)
    })
  })

  function handleVisibilityChange() {
    if (destroyed) return
    if (typeof document !== 'undefined' && document.hidden) {
      clearPoll()
    } else if (visible) {
      setupPoll(spec)
      if (pollTimer && !pollInFlight && inFlightUser === 0) void runRemote(spec.poll!.action, {}, true, 0)
    }
  }

  function setKey(key: string, value: unknown) {
    if (!isSafeKey(key)) return
    if (!Object.hasOwn(store, key) && Object.keys(store).length >= MAX_STORE_KEYS) return
    store[key] = value
  }

  function applyPatch(patch: Record<string, unknown>) {
    let count = Object.keys(store).length
    for (const [k, v] of Object.entries(patch)) {
      if (!isSafeKey(k)) continue
      const hasKey = Object.hasOwn(store, k)
      if (!hasKey && count >= MAX_STORE_KEYS) continue
      store[k] = v
      if (!hasKey) count += 1
    }
  }

  function applyRowContext(
    row: Record<string, unknown> | undefined,
    fromRow: Record<string, string> | undefined,
    extraSet: Record<string, unknown> | undefined,
  ) {
    const patch = createNullRecord()
    if (extraSet) {
      for (const [k, v] of Object.entries(extraSet)) {
        if (isSafeKey(k)) patch[k] = v
      }
    }
    if (row && fromRow) {
      for (const [dest, src] of Object.entries(fromRow)) {
        if (isSafeKey(dest)) patch[dest] = getOwn(row, src)
      }
    }
    if (Object.keys(patch).length > 0) applyPatch(patch)
  }

  function showToast(message: string, tone: UiTone = 'neutral') {
    if (destroyed) return
    toast = { message, tone }
    if (toastTimer) clearTimeout(toastTimer)
    toastTimer = setTimeout(() => {
      if (!destroyed) toast = null
    }, 3200)
  }

  function askConfirm(confirm: UiConfirmSpec): Promise<boolean> {
    if (pendingConfirm) {
      pendingConfirm.resolve(false)
      pendingConfirm = null
    }
    return new Promise((resolve) => {
      pendingConfirm = { confirm, resolve }
    })
  }

  async function dispatch(action: UiActionSpec, row?: Record<string, unknown>, depth = 0) {
    if (destroyed) return
    switch (action.kind) {
      case 'set':
        setKey(action.key, action.value)
        break
      case 'toggle':
        setKey(action.key, !getOwn(store, action.key))
        break
      case 'openSheet':
        if (getOwn(spec.sheets, action.sheet)) {
          applyRowContext(row, action.fromRow, action.set)
          activeSheetId = action.sheet
        }
        break
      case 'closeSheet':
        activeSheetId = null
        break
      case 'pushPage':
        if (getOwn(spec.pages, action.page)) {
          applyRowContext(row, action.fromRow, action.set)
          pageStack = [...pageStack, action.page]
        }
        break
      case 'popPage':
        pageStack = pageStack.slice(0, -1)
        break
      case 'copy': {
        const text = interpolateTemplate(action.text, store, computed, row)
        try {
          await navigator.clipboard.writeText(text)
          showToast('Copied', 'info')
        } catch {
          showToast('Copy failed', 'warning')
        }
        break
      }
      case 'openDeps': {
        if (onopendeps && !destroyed) {
          onopendeps(action.tools ?? [])
        }
        break
      }
      case 'remote': {
        if (action.confirm) {
          const ok = await askConfirm({
            ...action.confirm,
            title: interpolateTemplate(action.confirm.title, store, computed, row),
            message: interpolateTemplate(action.confirm.message, store, computed, row),
          })
          if (!ok || destroyed) return
        }
        // Match Flutter precedence: `args` overrides `sendKeys`, `fromRow` overrides both.
        const payload = createNullRecord()
        for (const k of action.sendKeys ?? []) {
          if (isSafeKey(k)) payload[k] = getOwn(store, k)
        }
        for (const [k, v] of Object.entries(action.args ?? {})) {
          if (isSafeKey(k)) payload[k] = v
        }
        if (row && action.fromRow) {
          for (const [dest, src] of Object.entries(action.fromRow)) {
            if (isSafeKey(dest)) payload[dest] = getOwn(row, src)
          }
        }
        await runRemote(action.action, payload, false, depth)
        break
      }
    }
  }

  async function runRemote(
    actionId: string,
    payload: Record<string, unknown>,
    isPoll: boolean,
    depth: number,
    ownerSeq?: number,
  ) {
    const seq = ownerSeq ?? ++actionSeq
    if (isPoll) {
      pollInFlight = true
    } else {
      inFlightUser += 1
    }
    try {
      const res = await onaction(actionId, payload, isPoll)
      if (destroyed || seq !== actionSeq) return
      if (res.patch && Object.keys(res.patch).length > 0) {
        applyPatch(res.patch)
      }
      for (const eff of res.effects ?? []) {
        if (destroyed || seq !== actionSeq) break
        await applyEffect(eff, depth, seq)
      }
    } catch (e) {
      if (!destroyed && !isPoll && seq === actionSeq) {
        showToast(e instanceof Error ? e.message : String(e), 'danger')
      }
    } finally {
      if (isPoll) {
        pollInFlight = false
      } else {
        inFlightUser = Math.max(0, inFlightUser - 1)
      }
    }
  }

  async function applyEffect(eff: UiEffect, depth: number, ownerSeq: number) {
    if (destroyed || ownerSeq !== actionSeq) return
    switch (eff.type) {
      case 'toast':
        showToast(interpolateTemplate(eff.message, store, computed), eff.tone ?? 'neutral')
        break
      case 'openSheet':
        if (getOwn(spec.sheets, eff.sheet)) activeSheetId = eff.sheet
        break
      case 'closeSheet':
        activeSheetId = null
        break
      case 'pushPage':
        if (getOwn(spec.pages, eff.page)) pageStack = [...pageStack, eff.page]
        break
      case 'popPage':
        pageStack = pageStack.slice(0, -1)
        break
      case 'copy':
        try {
          await navigator.clipboard.writeText(interpolateTemplate(eff.text, store, computed))
          if (!destroyed && ownerSeq === actionSeq) showToast('Copied', 'info')
        } catch {
          if (!destroyed && ownerSeq === actionSeq) showToast('Copy failed', 'warning')
        }
        break
      case 'trigger':
        if (depth < 3) await runRemote(eff.action, {}, false, depth + 1, ownerSeq)
        break
      case 'runJob':
        if (onrunjob && !destroyed && ownerSeq === actionSeq) {
          const title = eff.title ? interpolateTemplate(eff.title, store, computed) : undefined
          void onrunjob(eff.method, eff.args ?? {}, title)
        }
        break
      case 'openDeps':
        if (onopendeps && !destroyed && ownerSeq === actionSeq) {
          onopendeps(eff.tools ?? [])
        }
        break
    }
  }

  onMount(() => {
    if (typeof document !== 'undefined') {
      document.addEventListener('visibilitychange', handleVisibilityChange)
    }
    if (spec.initAction) void runRemote(spec.initAction, {}, false, 0)
  })

  onDestroy(() => {
    destroyed = true
    if (typeof document !== 'undefined') {
      document.removeEventListener('visibilitychange', handleVisibilityChange)
    }
    clearPoll()
    if (toastTimer) clearTimeout(toastTimer)
    if (pendingConfirm) {
      pendingConfirm.resolve(false)
      pendingConfirm = null
    }
  })

  let currentPageId = $derived(pageStack.length > 0 ? pageStack[pageStack.length - 1] : null)
  let currentPage = $derived(currentPageId ? (getOwn(spec.pages, currentPageId) ?? null) : null)
  let activeSheet = $derived(activeSheetId ? (getOwn(spec.sheets, activeSheetId) ?? null) : null)
</script>

{#if toast}
  <div class="r-toast r-toast-{toast.tone}">{toast.message}</div>
{/if}

{#if currentPage}
  <div class="r-subpage-bar">
    <Button variant="ghost" onclick={() => (pageStack = pageStack.slice(0, -1))}>← Back</Button>
    <span class="r-subpage-title">{interpolateTemplate(currentPage.title, store, computed)}</span>
  </div>
  <ReactivePluginNode node={currentPage.body} {store} {computed} {userBusy} {allowNetwork} {resolveAsset} onset={setKey} ondispatch={dispatch} />
{:else}
  {#if (spec.headerActions && spec.headerActions.length > 0) || spec.fab}
    <div class="r-top-actions">
      {#each spec.headerActions ?? [] as ha (ha.id)}
        <Button
          variant="ghost"
          icon={ha.icon}
          disabled={userBusy}
          onclick={() => void dispatch(ha.action)}
        >{ha.label}</Button>
      {/each}
      {#if spec.fab}
        <Button
          variant="primary"
          icon={spec.fab.icon}
          disabled={userBusy}
          onclick={() => void dispatch(spec.fab!.action)}
        >{spec.fab.label}</Button>
      {/if}
    </div>
  {/if}
  <ReactivePluginNode node={spec.root} {store} {computed} {userBusy} {allowNetwork} {resolveAsset} onset={setKey} ondispatch={dispatch} />
{/if}

{#if activeSheet}
  <div class="r-backdrop" role="dialog" aria-modal="true">
    <div class="r-modal">
      <Card>
        <div class="r-modal-body">
          <h3 class="r-modal-title">{interpolateTemplate(activeSheet.title, store, computed)}</h3>
          <ReactivePluginNode node={activeSheet.body} {store} {computed} {userBusy} {allowNetwork} {resolveAsset} onset={setKey} ondispatch={dispatch} />
          <div class="r-modal-actions">
            <Button variant="ghost" onclick={() => (activeSheetId = null)}>Cancel</Button>
            {#if activeSheet.submitAction}
              <Button
                variant={activeSheet.destructive ? 'destructive' : 'primary'}
                disabled={userBusy}
                onclick={() => void dispatch(activeSheet!.submitAction!)}
              >{activeSheet.submitLabel ?? 'OK'}</Button>
            {/if}
          </div>
        </div>
      </Card>
    </div>
  </div>
{/if}

{#if pendingConfirm}
  <div class="r-backdrop" role="alertdialog" aria-modal="true">
    <div class="r-modal">
      <Card>
        <div class="r-modal-body">
          <h3 class="r-modal-title">{pendingConfirm.confirm.title}</h3>
          <p class="r-confirm-msg">{pendingConfirm.confirm.message}</p>
          <div class="r-modal-actions">
            <Button
              variant="ghost"
              onclick={() => {
                const p = pendingConfirm
                pendingConfirm = null
                p?.resolve(false)
              }}
            >Cancel</Button>
            <Button
              variant={pendingConfirm.confirm.destructive ? 'destructive' : 'primary'}
              onclick={() => {
                const p = pendingConfirm
                pendingConfirm = null
                p?.resolve(true)
              }}
            >{pendingConfirm.confirm.confirmLabel ?? 'Confirm'}</Button>
          </div>
        </div>
      </Card>
    </div>
  </div>
{/if}

<style>
  .r-toast {
    position: fixed;
    bottom: 20px;
    left: 50%;
    transform: translateX(-50%);
    z-index: 70;
    max-width: min(440px, calc(100vw - 32px));
    padding: 8px 14px;
    border-radius: 8px;
    font-size: 12.5px;
    background: var(--surface-card, #1f1f23);
    color: var(--text-primary);
    border-left: 3px solid var(--color-accent);
    box-shadow: 0 6px 24px rgba(0, 0, 0, 0.42);
  }
  .r-toast-success { border-left-color: var(--color-success); }
  .r-toast-info { border-left-color: var(--color-info); }
  .r-toast-danger, .r-toast-warning { border-left-color: var(--color-danger); }
  .r-subpage-bar { display: flex; align-items: center; gap: 8px; }
  .r-top-actions { display: flex; align-items: center; justify-content: flex-end; gap: 8px; margin-bottom: 10px; flex-wrap: wrap; }
  .r-subpage-title { font-size: 14px; font-weight: 600; color: var(--text-primary); }
  .r-backdrop {
    position: fixed; inset: 0; background: rgba(0, 0, 0, 0.52);
    display: flex; align-items: center; justify-content: center; padding: 16px; z-index: 60;
  }
  .r-modal { width: min(460px, 100%); max-height: 85vh; overflow-y: auto; }
  .r-modal-body { display: flex; flex-direction: column; gap: 12px; }
  .r-modal-title { margin: 0; font-size: 15px; font-weight: 600; color: var(--text-primary); }
  .r-confirm-msg { margin: 0; font-size: 13px; color: var(--text-secondary); }
  .r-modal-actions { display: flex; justify-content: flex-end; gap: 8px; }
</style>
