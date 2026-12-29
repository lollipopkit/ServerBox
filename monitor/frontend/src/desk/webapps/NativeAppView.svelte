<script lang="ts">
  /// Native desk window host for `wasm` apps implementing `sbm:app/ui` (`spec` + `action`).
  /// Reuses `AppSudoDialog` when an interactive user action requires `root`.

  import { onDestroy, onMount, tick, untrack } from 'svelte'
  import { LL, locale } from '../../i18n/i18n-svelte'
  import { ApiError } from '../../lib/api'
  import { errorText } from '../../lib/errorText'
  import type { SudoAsk } from '../../../../sdk/serverbox-desk/src/protocol'
  import { deskApi, type AppDepCheckReport } from '../deskApi'
  import { useDesk } from '../deskState.svelte'
  import { app } from '../registry.svelte'
  import Button from '../lk/Button.svelte'
  import Card from '../lk/Card.svelte'
  import IconButton from '../lk/IconButton.svelte'
  import Spinner from '../lk/Spinner.svelte'
  import AppToolbar from '../sys/AppToolbar.svelte'
  import { useLifecycle, useWindow } from '../sys/window.svelte'
  import AppSudoDialog from './AppSudoDialog.svelte'
  import type { SudoGiven } from './bridge.svelte'
  import PluginDepsModal from './PluginDepsModal.svelte'
  import ReactivePluginView from './ReactivePluginView.svelte'
  import { createNullRecord, getOwn, isSafeKey, type UiActionResult, type UiSpec } from './uiNode'

  const win = useWindow()
  const life = useLifecycle()
  const desk = useDesk()

  let spec = $state<UiSpec | null>(null)
  let reactiveView = $state<{
    refresh: () => Promise<void>
    applyState: (patch: Record<string, unknown>) => void
    clearSecretFields: (onlyKeys?: string[]) => void
  } | null>(null)
  let loading = $state(false)
  let error = $state<string | null>(null)
  let seq = 0
  let destroyed = false
  let assetEpoch = $state(0)
  let lastAppSpec: ReturnType<typeof app> = undefined
  // eslint-disable-next-line svelte/prefer-svelte-reactivity -- internal promise/blob-URL bookkeeping, never rendered from
  const assetUrlCache = new Map<string, Promise<string | null>>()
  // eslint-disable-next-line svelte/prefer-svelte-reactivity -- internal promise/blob-URL bookkeeping, never rendered from
  const ownedObjectUrls = new Set<string>()

  let registeredApp = $derived(app(win.appId))
  let allowNetwork = $derived(registeredApp?.permissions?.includes('network') ?? false)
  let supportsAppDeps = $derived(
    desk.caps === undefined || (desk.caps.features?.includes('app_deps') ?? false),
  )

  function resetAssetCache() {
    assetEpoch += 1
    assetUrlCache.clear()
    if (ownedObjectUrls.size > 0) {
      const stale = [...ownedObjectUrls]
      ownedObjectUrls.clear()
      void tick().then(() => {
        for (const url of stale) URL.revokeObjectURL(url)
      })
    }
  }

  function resolvePluginAssetForEpoch(relPath: string, epoch: number): Promise<string | null> {
    if (epoch !== assetEpoch) return Promise.resolve(null)
    const cached = assetUrlCache.get(relPath)
    if (cached) return cached
    const promise = deskApi
      .appAssetUrl(desk.entry, win.appId, relPath)
      .then((url) => {
        if (!url) {
          if (epoch === assetEpoch) assetUrlCache.delete(relPath)
          return null
        }
        if (destroyed || epoch !== assetEpoch) {
          if (url.startsWith('blob:')) URL.revokeObjectURL(url)
          return null
        }
        if (url.startsWith('blob:')) ownedObjectUrls.add(url)
        return url
      })
      .catch(() => {
        if (epoch === assetEpoch) assetUrlCache.delete(relPath)
        return null
      })
    assetUrlCache.set(relPath, promise)
    return promise
  }

  let resolvePluginAsset = $derived.by(() => {
    const epoch = assetEpoch
    return (relPath: string) => resolvePluginAssetForEpoch(relPath, epoch)
  })

  // When WebApps.#reload() replaces the registered AppSpec (package sha256 or
  // permissions changed), drop cached blob URLs and reload the spec so open
  // native app windows display updated assets immediately.
  $effect(() => {
    const current = registeredApp
    if (!current) return
    if (lastAppSpec === undefined) {
      lastAppSpec = current
      return
    }
    if (current !== lastAppSpec) {
      lastAppSpec = current
      untrack(() => {
        resetAssetCache()
        depsReport = null
        depsProbeState = 'idle'
        depsModalPending = false
        depsModalOpen = false
        depsError = null
        depsErrorPreselect = []
        void load(true)
        void loadDeps()
      })
    }
  })
  let lastDepsLocale: string | undefined = undefined
  $effect(() => {
    const loc = $locale
    if (lastDepsLocale === undefined) {
      lastDepsLocale = loc
      return
    }
    if (loc !== lastDepsLocale) {
      lastDepsLocale = loc
      untrack(() => {
        if (
          depsProbeState === 'loading' ||
          depsProbeState === 'loaded' ||
          depsReport !== null
        ) {
          void loadDeps()
        }
      })
    }
  })
  let activeJob = $state<{
    title: string
    lines: string[]
    running: boolean
    error?: string
    isDepsInstall?: boolean
    displayCmd?: string
  } | null>(null)
  let jobTimer: ReturnType<typeof setTimeout> | null = null

  let depsReport = $state<AppDepCheckReport | null>(null)
  let depsProbeState = $state<'idle' | 'loading' | 'loaded' | 'none' | 'error'>('idle')
  let depsModalOpen = $state(false)
  let depsModalPending = false
  let depsPreselect = $state<string[]>([])
  let depsError = $state<string | null>(null)
  let depsErrorPreselect = $state<string[]>([])
  let depsSeq = 0
  let depsActionableCount = $derived(
    depsReport
      ? depsReport.missingRequiredCount +
          depsReport.outdatedRequiredCount +
          depsReport.missingOptionalCount
      : 0,
  )

  let sudoPrompt = $state<{
    ask: SudoAsk
    remembered: boolean
    run: (given: SudoGiven) => Promise<void>
    decline: () => void
  } | null>(null)

  function appTitle(): string {
    return app(win.appId)?.title($LL) ?? win.appId
  }

  function needsSudoRetry(e: unknown): boolean {
    if (!(e instanceof ApiError) || e.status !== 403) return false
    const code = e.code ?? (e.body?.error as string | undefined)
    const msg = ((e.body?.message as string | undefined) ?? e.message ?? '').trim().toLowerCase()
    // Monitor returns `permissionDenied` with `message: "sudo"` when the app
    // holds the `root` permission but needs a verified sudo password; missing
    // manifest permission returns `message: "root"` and must not prompt.
    return code === 'permissionDenied' && msg === 'sudo'
  }

  function isSudoRejected(e: unknown): boolean {
    if (!(e instanceof ApiError) || e.status !== 403) return false
    const code = e.code ?? (e.body?.error as string | undefined)
    return code === 'sudo_rejected'
  }

  function isJobSudoError(err?: { error: string; message?: string }): boolean {
    if (!err) return false
    return err.error === 'permissionDenied' && (err.message ?? '').trim().toLowerCase() === 'sudo'
  }

  function hadNoPluginOutput(
    view: { hasOutput?: boolean; error?: { error: string; message?: string } },
    lines: string[],
  ): boolean {
    if (typeof view.hasOutput === 'boolean') return !view.hasOutput
    if (lines.length === 0) return true
    // Older Monitor versions omit `hasOutput` and push a synthetic `✕ ...` line on failure.
    if (lines.length === 1 && view.error) {
      const synthetic = view.error.message
        ? `✕ ${view.error.error}: ${view.error.message}`
        : `✕ ${view.error.error}`
      return lines[0] === synthetic
    }
    return false
  }

  function clearSudoPrompt() {
    const prev = sudoPrompt
    sudoPrompt = null
    prev?.decline()
  }

  async function askSudoOnce(label: string): Promise<SudoGiven | null> {
    if (destroyed) return null
    const remembered = await deskApi
      .sudoRemembered(desk.entry)
      .then((r) => r.remembered)
      .catch(() => false)
    if (destroyed) return null
    clearSudoPrompt()
    return await new Promise<SudoGiven | null>((resolve) => {
      let settled = false
      const settle = (val: SudoGiven | null) => {
        if (settled) return
        settled = true
        resolve(val)
      }
      const entry = {
        ask: { title: appTitle(), body: label },
        remembered,
        run: async (given: SudoGiven) => {
          if (sudoPrompt === entry) sudoPrompt = null
          settle(given)
        },
        decline: () => {
          if (sudoPrompt === entry) sudoPrompt = null
          reactiveView?.clearSecretFields()
          settle(null)
        },
      }
      sudoPrompt = entry
    })
  }

  async function withSudoRetry<T>(
    label: string,
    exec: (sudo?: SudoGiven) => Promise<T>,
  ): Promise<T> {
    try {
      return await exec(undefined)
    } catch (e) {
      if (!needsSudoRetry(e) || destroyed) throw e
      const remembered = await deskApi
        .sudoRemembered(desk.entry)
        .then((r) => r.remembered)
        .catch(() => false)
      if (destroyed) throw e
      clearSudoPrompt()
      return await new Promise<T>((resolve, reject) => {
        let settled = false
        const entry = {
          ask: { title: appTitle(), body: label },
          remembered,
          run: async (given: SudoGiven) => {
            try {
              const out = await exec(given)
              if (sudoPrompt === entry) sudoPrompt = null
              reactiveView?.clearSecretFields()
              if (!settled) {
                settled = true
                resolve(out)
              }
            } catch (err) {
              // Keep secret inputs only when sudo itself was rejected so the
              // user can retry the password; clear on any other terminal error.
              if (!needsSudoRetry(err) && !isSudoRejected(err)) {
                if (sudoPrompt === entry) sudoPrompt = null
                reactiveView?.clearSecretFields()
                if (!settled) {
                  settled = true
                  reject(err)
                }
              }
              throw err
            }
          },
          decline: () => {
            if (sudoPrompt === entry) sudoPrompt = null
            reactiveView?.clearSecretFields()
            if (!settled) {
              settled = true
              reject(e)
            }
          },
        }
        sudoPrompt = entry
      })
    }
  }

  async function load(force = false) {
    if (destroyed || (loading && !force)) return
    const reqSeq = ++seq
    loading = true
    error = null
    try {
      const res = await deskApi.appUiSpec(desk.entry, win.appId, {})
      if (destroyed || reqSeq !== seq) return
      spec = res.spec as UiSpec
    } catch (e) {
      if (destroyed || reqSeq !== seq) return
      error = e instanceof Error ? e.message : String(e)
    } finally {
      if (!destroyed && reqSeq === seq) loading = false
    }
  }

  async function loadDeps(surfaceError = false) {
    if (!supportsAppDeps) {
      depsSeq += 1
      depsModalPending = false
      depsModalOpen = false
      depsReport = null
      depsProbeState = 'none'
      depsError = null
      return
    }
    const mySeq = ++depsSeq
    depsProbeState = 'loading'
    try {
      const rep = await deskApi.appDeps(desk.entry, win.appId, $locale)
      if (destroyed || mySeq !== depsSeq) return
      depsReport = rep
      depsProbeState = rep ? 'loaded' : 'none'
      depsError = null
      if (!rep) {
        depsModalOpen = false
      }
      if (depsModalPending) {
        depsModalPending = false
        if (rep) {
          depsModalOpen = true
        }
      }
    } catch (e) {
      if (destroyed || mySeq !== depsSeq) return
      const pending = depsModalPending
      depsModalPending = false
      depsProbeState = 'error'
      if (surfaceError || pending) {
        depsError = errorText(e)
      }
      // Background dependency probing stays non-fatal and never blocks the plugin UI.
    }
  }

  async function openDepsModal(preselect: string[] = []) {
    depsPreselect = preselect
    depsErrorPreselect = preselect
    depsError = null
    if (depsReport) {
      depsModalPending = false
      depsModalOpen = true
      return
    }
    depsModalPending = true
    await loadDeps(true)
  }

  async function handleToolbarRefresh() {
    resetAssetCache()
    void loadDeps()
    if (spec && reactiveView && !error) {
      await reactiveView.refresh()
      return
    }
    await load(true)
  }

  async function handleReactiveAction(
    actionId: string,
    payload: Record<string, unknown>,
    isPoll: boolean,
  ): Promise<UiActionResult> {
    const call = (sudo?: SudoGiven) =>
      deskApi
        .appUiAction(
          desk.entry,
          win.appId,
          { actionId, payload: JSON.stringify(payload) },
          sudo,
        )
        .then((res) => res.result as UiActionResult)
    if (isPoll) return call(undefined)
    return withSudoRetry(actionId, call)
  }

  function stopJobPoll() {
    if (jobTimer) {
      clearTimeout(jobTimer)
      jobTimer = null
    }
  }

  let jobRunSeq = 0

  async function handleRunJob(
    method: string,
    args: Record<string, unknown>,
    title?: string,
    sudo?: SudoGiven,
    canPromptSudo = true,
  ) {
    stopJobPoll()
    const myRun = ++jobRunSeq
    activeJob = { title: title ?? method, lines: [], running: true }
    try {
      const started = await deskApi.startAppJob(desk.entry, win.appId, method, args, sudo)
      if (destroyed || myRun !== jobRunSeq) return
      let since = started.next
      const startedLines = started.lines.map((l) => l.text)
      // Retry with sudo only when the job failed before emitting any plugin output,
      // so partially completed multi-step jobs are never re-run automatically.
      const hadNoSideEffectOutput = hadNoPluginOutput(started, startedLines)
      if (
        started.state === 'failed' &&
        canPromptSudo &&
        hadNoSideEffectOutput &&
        isJobSudoError(started.error)
      ) {
        const given = await askSudoOnce(title ?? method)
        if (destroyed || myRun !== jobRunSeq) return
        if (given) {
          await handleRunJob(method, args, title, given, false)
          return
        }
      }
      activeJob = {
        title: title ?? method,
        lines: startedLines.slice(-2000),
        running: started.state === 'running',
        error: started.error?.message || started.error?.error,
      }
      if (started.state !== 'running') return

      let backoffMs = 600
      const schedulePoll = (delayMs: number) => {
        stopJobPoll()
        jobTimer = setTimeout(async () => {
          jobTimer = null
          if (destroyed || myRun !== jobRunSeq || !activeJob?.running) return
          try {
            const view = await deskApi.appJob(desk.entry, win.appId, since)
            if (destroyed || myRun !== jobRunSeq || !activeJob) return
            if (!view) {
              activeJob = { ...activeJob, running: false, error: 'Job ended or agent restarted' }
              return
            }
            backoffMs = 600
            since = view.next
            const merged = [...activeJob.lines, ...view.lines.map((l) => l.text)].slice(-2000)
            const stillRunning = view.state === 'running'
            if (
              view.state === 'failed' &&
              canPromptSudo &&
              hadNoPluginOutput(view, merged) &&
              isJobSudoError(view.error)
            ) {
              const given = await askSudoOnce(title ?? method)
              if (destroyed || myRun !== jobRunSeq) return
              if (given) {
                await handleRunJob(method, args, title, given, false)
                return
              }
            }
            activeJob = {
              ...activeJob,
              lines: merged,
              running: stillRunning,
              error: view.error?.message || view.error?.error,
            }
            if (stillRunning) schedulePoll(backoffMs)
          } catch (e) {
            if (destroyed || myRun !== jobRunSeq || !activeJob) return
            // Keep job running/cancellable on transient poll errors and retry with backoff.
            backoffMs = Math.min(5000, Math.round(backoffMs * 1.6))
            activeJob = {
              ...activeJob,
              error: `Connection interrupted, retrying... (${e instanceof Error ? e.message : String(e)})`,
            }
            schedulePoll(backoffMs)
          }
        }, delayMs)
      }
      schedulePoll(backoffMs)
    } catch (e) {
      if (destroyed || myRun !== jobRunSeq) return
      activeJob = {
        title: title ?? method,
        lines: [],
        running: false,
        error: e instanceof Error ? e.message : String(e),
      }
    }
  }

  async function handleInstallDeps(
    tools: string[],
    displayCmd: string,
    expectedPackages: string[],
  ) {
    depsModalOpen = false
    stopJobPoll()
    const myRun = ++jobRunSeq
    const title = `${$LL.deskDeps()} · ${tools.join(', ')}`
    let started: Awaited<ReturnType<typeof deskApi.installAppDeps>>
    try {
      started = await withSudoRetry(displayCmd, (sudo) =>
        deskApi.installAppDeps(desk.entry, win.appId, tools, $locale, sudo, expectedPackages),
      )
    } catch (e) {
      if (destroyed || myRun !== jobRunSeq) return
      // User dismissed AppSudoDialog: cancel quietly without an error log dialog.
      if (needsSudoRetry(e)) return
      activeJob = {
        title,
        lines: [],
        running: false,
        error: errorText(e),
        isDepsInstall: true,
        displayCmd,
      }
      return
    }
    if (destroyed || myRun !== jobRunSeq) return
    const startedJobId = started.id
    let since = started.next
    const startedLines = started.lines.map((l) => l.text)
    activeJob = {
      title,
      lines: startedLines.slice(-2000),
      running: started.state === 'running',
      error: started.error?.message || started.error?.error,
      isDepsInstall: true,
      displayCmd,
    }
    if (started.state !== 'running') {
      void loadDeps()
      if (started.state === 'succeeded') void reactiveView?.refresh()
      return
    }

    let backoffMs = 600
    const schedulePoll = (delayMs: number) => {
      stopJobPoll()
      jobTimer = setTimeout(async () => {
        jobTimer = null
        if (destroyed || myRun !== jobRunSeq || !activeJob?.running) return
        try {
          const view = await deskApi.appJob(desk.entry, win.appId, since)
          if (destroyed || myRun !== jobRunSeq || !activeJob) return
          if (!view || view.id !== startedJobId) {
            // Stop cleanly without copying another job's lines/outcome if the
            // app's latest job slot was replaced between polls.
            activeJob = { ...activeJob, running: false, error: $LL.deskJobEnded() }
            void loadDeps()
            return
          }
          backoffMs = 600
          since = view.next
          const merged = [...activeJob.lines, ...view.lines.map((l) => l.text)].slice(-2000)
          const stillRunning = view.state === 'running'
          activeJob = {
            ...activeJob,
            lines: merged,
            running: stillRunning,
            error: view.error?.message || view.error?.error,
          }
          if (!stillRunning) {
            // Re-probe after any terminal state (even partial failure/cancel)
            // so installed packages are reflected immediately.
            void loadDeps()
            if (view.state === 'succeeded') {
              void reactiveView?.refresh()
            }
          } else {
            schedulePoll(backoffMs)
          }
        } catch (e) {
          if (destroyed || myRun !== jobRunSeq || !activeJob) return
          backoffMs = Math.min(5000, Math.round(backoffMs * 1.6))
          activeJob = {
            ...activeJob,
            error: $LL.deskJobRetrying({ error: errorText(e) }),
          }
          schedulePoll(backoffMs)
        }
      }, delayMs)
    }
    schedulePoll(backoffMs)
  }

  async function handleCancelJob() {
    try {
      await deskApi.cancelAppJob(desk.entry, win.appId)
    } catch (e) {
      console.warn('Failed to cancel app job:', e)
    }
  }

  $effect(() => {
    const view = reactiveView
    const currentSpec = spec
    const st = win.appState as Record<string, unknown> | null
    if (!view || !currentSpec || !st) return
    const patch = createNullRecord()
    for (const [k, v] of Object.entries(st)) {
      if (isSafeKey(k) && Object.hasOwn(currentSpec.initialState, k)) {
        patch[k] = v
      }
    }
    const rawSearch = getOwn(st, 'search')
    const rawQuery = getOwn(st, 'query')
    const q = typeof rawSearch === 'string' ? rawSearch : typeof rawQuery === 'string' ? rawQuery : null
    if (q !== null && Object.hasOwn(currentSpec.initialState, 'search') && typeof patch.search !== 'string') {
      patch.search = q
    }
    if (Object.keys(patch).length > 0) {
      view.applyState(patch)
    }
  })

  onMount(() => {
    void load()
    void loadDeps()
  })

  onDestroy(() => {
    destroyed = true
    seq += 1
    depsModalPending = false
    stopJobPoll()
    clearSudoPrompt()
    for (const url of ownedObjectUrls) {
      URL.revokeObjectURL(url)
    }
    ownedObjectUrls.clear()
    assetUrlCache.clear()
  })
</script>

<AppToolbar title={appTitle()}>
  {#snippet actions()}
    {#if depsReport}
      <Button variant="ghost" onclick={() => void openDepsModal()}>
        {$LL.deskDeps()}{#if depsActionableCount > 0} ({depsActionableCount}){/if}
      </Button>
    {/if}
    <IconButton icon="refresh" label={$LL.refresh()} disabled={loading} onclick={() => void handleToolbarRefresh()} />
  {/snippet}
</AppToolbar>

<div class="native-app-body">
  {#if depsError}
    <div class="deps-banner danger">
      <div class="deps-banner-body">
        <strong>{$LL.deskDeps()}</strong>
        <span class="deps-banner-sub">{depsError}</span>
      </div>
      <div class="deps-banner-actions">
        <Button variant="ghost" onclick={() => void openDepsModal(depsErrorPreselect)}>
          {$LL.refresh()}
        </Button>
        <Button variant="ghost" onclick={() => (depsError = null)}>✕</Button>
      </div>
    </div>
  {/if}
  {#if depsReport}
    {#if depsReport.outdatedRequiredCount > 0}
      {@const outdated = depsReport.items.find((i) => i.required && i.status.kind === 'outdated' && !i.groupSatisfied)}
      {#if outdated}
        <div class="deps-banner danger">
          <div class="deps-banner-body">
            <strong>{$LL.deskDepsOutdatedRequired({ tool: outdated.tool })}</strong>
            {#if outdated.status.kind === 'outdated'}
              <span class="deps-banner-sub">{outdated.status.reason}</span>
            {/if}
          </div>
          <Button variant="ghost" onclick={() => void openDepsModal([outdated.tool])}>{$LL.deskDeps()}</Button>
        </div>
      {/if}
    {:else if depsReport.missingRequiredCount > 0}
      {@const reqNames = depsReport.items.filter((i) => i.required && i.status.kind === 'missing' && !i.groupSatisfied).map((i) => i.tool)}
      <div class="deps-banner warn">
        <div class="deps-banner-body">
          <strong>{$LL.deskDepsMissingRequired({ tools: reqNames.join(' / ') })}</strong>
          {#if depsReport.host.packageManager}
            <span class="deps-banner-sub">{depsReport.host.distroName} · {depsReport.host.packageManager}</span>
          {/if}
        </div>
        <Button variant="primary" onclick={() => void openDepsModal()}>
          {depsReport.host.canAutoInstall ? $LL.deskDepsInstallCount({ count: depsReport.missingRequiredCount }) : $LL.deskDepsCommand()}
        </Button>
      </div>
    {:else if depsReport.missingOptionalCount > 0}
      {@const optTools = depsReport.items.filter((i) => !i.required && !i.manualOnly && i.status.kind === 'missing' && !i.groupSatisfied).map((i) => i.tool)}
      {#if optTools.length > 0}
        <div class="deps-strip">
          <span class="deps-strip-label">{$LL.deskDepsMissingOptional({ count: optTools.length })}</span>
          <span class="deps-strip-chips">
            {#each optTools.slice(0, 3) as t (t)}
              <code>{t}</code>
            {/each}
            {#if optTools.length > 3}
              <code>+{optTools.length - 3}</code>
            {/if}
          </span>
          <Button variant="ghost" onclick={() => void openDepsModal()}>
            {$LL.deskDepsInstallCount({ count: optTools.length })}
          </Button>
        </div>
      {/if}
    {/if}
  {/if}

  {#if loading && !spec}
    <div class="native-app-center"><Spinner size="md" /></div>
  {:else if error}
    <Card>
      <p class="native-app-err">{error}</p>
    </Card>
  {/if}

  {#if spec}
    <ReactivePluginView
      bind:this={reactiveView}
      {spec}
      {allowNetwork}
      visible={life.state === 'active' || life.state === 'visible'}
      resolveAsset={resolvePluginAsset}
      onaction={handleReactiveAction}
      onrunjob={handleRunJob}
      onopendeps={(tools) => void openDepsModal(tools)}
    />
  {/if}

  {#if activeJob}
    <div class="native-job-backdrop" role="dialog" aria-modal="true">
      <div class="native-job-modal">
        <div class="native-job-head">
          <strong>{activeJob.title}</strong>
          {#if activeJob.running}
            <Spinner size="sm" />
          {/if}
        </div>
        <pre class="native-job-log">{activeJob.lines.join('\n') || (activeJob.running ? '...' : '—')}</pre>
        {#if activeJob.error}
          <p class="native-app-err">{activeJob.error}</p>
          {#if activeJob.isDepsInstall}
            <p class="native-app-err">{$LL.deskDepsInstallFailedHint()}</p>
          {/if}
        {/if}
        <div class="native-job-actions">
          {#if !activeJob.running && activeJob.error && activeJob.displayCmd}
            <Button
              variant="ghost"
              onclick={() => void navigator.clipboard.writeText(activeJob!.displayCmd!).catch(() => {})}
            >
              {$LL.deskDepsCopy()}
            </Button>
          {/if}
          {#if activeJob.running}
            <Button variant="ghost" onclick={() => void handleCancelJob()}>{$LL.cancel()}</Button>
          {:else}
            <Button variant="primary" onclick={() => (activeJob = null)}>OK</Button>
          {/if}
        </div>
      </div>
    </div>
  {/if}
</div>

{#if depsModalOpen && depsReport}
  <PluginDepsModal
    title={appTitle()}
    report={depsReport}
    preselectTools={depsPreselect}
    onplan={(tools) => deskApi.planAppDeps(desk.entry, win.appId, tools, $locale)}
    oninstall={(tools, displayCmd, pkgs) => void handleInstallDeps(tools, displayCmd, pkgs)}
    onclose={() => (depsModalOpen = false)}
  />
{/if}

<AppSudoDialog
  app={appTitle()}
  ask={sudoPrompt?.ask ?? null}
  remembered={sudoPrompt?.remembered ?? false}
  run={(given) => sudoPrompt?.run(given) ?? Promise.resolve()}
  onclose={() => sudoPrompt?.decline()}
/>

<style>
  .native-app-body {
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    padding: 14px 16px;
    box-sizing: border-box;
    display: flex;
    flex-direction: column;
    gap: 10px;
  }

  .native-app-center {
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 48px 0;
  }

  .native-app-err {
    margin: 0;
    color: var(--color-danger);
    font-size: 13px;
  }

  .native-job-backdrop {
    position: fixed;
    inset: 0;
    background: rgba(0, 0, 0, 0.42);
    display: flex;
    align-items: center;
    justify-content: center;
    z-index: 40;
    padding: 16px;
  }

  .native-job-modal {
    width: min(560px, 100%);
    max-height: 75vh;
    background: var(--color-surface);
    border: 1px solid var(--color-border);
    border-radius: 12px;
    padding: 14px;
    display: flex;
    flex-direction: column;
    gap: 10px;
  }

  .native-job-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    font-size: 14px;
  }

  .native-job-log {
    margin: 0;
    padding: 10px;
    border-radius: 8px;
    background: var(--color-surface-2, rgba(0, 0, 0, 0.06));
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 11.5px;
    line-height: 1.4;
    overflow: auto;
    min-height: 140px;
    max-height: 45vh;
    white-space: pre-wrap;
    word-break: break-word;
  }

  .native-job-actions {
    display: flex;
    justify-content: flex-end;
    gap: 8px;
  }

  .deps-banner {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-11);
    padding: var(--space-9) var(--space-13);
    border-radius: var(--radius-md);
    border: 1px solid var(--border-hairline);
    font-size: var(--text-13);
  }

  .deps-banner.warn {
    background: var(--color-warning-soft);
    border-color: color-mix(in srgb, var(--color-warning) 35%, transparent);
  }

  .deps-banner.danger {
    background: var(--color-danger-soft);
    border-color: color-mix(in srgb, var(--color-danger) 35%, transparent);
  }

  .deps-banner-body {
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
    min-width: 0;
  }

  .deps-banner-actions {
    display: inline-flex;
    align-items: center;
    gap: var(--space-5);
    flex-shrink: 0;
  }

  .deps-banner-sub {
    font-size: var(--text-12);
    color: var(--text-secondary);
  }

  .deps-strip {
    display: flex;
    align-items: center;
    gap: var(--space-9);
    flex-wrap: wrap;
    padding: var(--space-7) var(--space-11);
    border-radius: var(--radius-control);
    background: var(--surface-card);
    border: 1px solid var(--border-hairline);
    font-size: var(--text-12);
  }

  .deps-strip-label {
    color: var(--text-secondary);
    font-weight: var(--weight-medium);
  }

  .deps-strip-chips {
    display: inline-flex;
    gap: var(--space-5);
    flex: 1;
    flex-wrap: wrap;
  }

  .deps-strip-chips code {
    font-family: var(--font-mono);
    font-size: var(--text-11);
    padding: var(--space-1) var(--space-7);
    border-radius: var(--radius-xs);
    background: var(--surface-control);
  }
</style>
