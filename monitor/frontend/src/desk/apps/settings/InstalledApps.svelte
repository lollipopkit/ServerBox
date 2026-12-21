<script lang="ts">
  /// Apps installed on this server's agent (`api::apps`): upload a
  /// package, approve what it asks for, remove it. Approving and removing ask
  /// the account's password. A change reaches this desk's Apps at once;
  /// other desks see it when they next start.

  import { AppIcon, Badge, Button, Group, Input, Row } from '../../lk'
  import { accessProblem } from '../../../lib/access'
  import { errorText } from '../../../lib/errorText'
  import { LL } from '../../../i18n/i18n-svelte'
  import { permissionText as describePermission } from '../../../lib/appPermissions'
  import { api, ApiError } from '../../../lib/api'
  import type { InstalledApp } from '../../../types'
  import type { IconTone } from '../../lk/AppIcon.svelte'
  import { capabilitiesStore } from '../../../lib/capabilities.svelte'
  import { servers } from '../../../lib/servers.svelte'
  import ReauthDialog from '../../../components/ReauthDialog.svelte'

  interface Props {
    /// Adds what changed to this desk.
    onchange: () => Promise<void>
  }

  const { onchange }: Props = $props()

  const canCatalogSources = $derived(
    capabilitiesStore.byServer[servers.currentId]?.features?.includes('catalog_sources') === true,
  )

  let apps = $state<InstalledApp[]>([])
  let officialSources = $state<string[]>([])
  let extraSources = $state<{ url: string; createdAt: string }[]>([])
  let newSourceUrl = $state('')
  let sourceError = $state('')
  let error = $state('')
  let busy = $state(false)
  let sourcesReqSeq = 0
  let fileInput = $state<HTMLInputElement | null>(null)
  let asking = $state<
    | { kind: 'approve'; app: InstalledApp }
    | { kind: 'remove'; app: InstalledApp }
    | { kind: 'addSource'; url: string }
    | { kind: 'removeSource'; url: string }
    | null
  >(null)

  async function loadApps() {
    error = ''
    try {
      apps = (await api.listApps()).apps
    } catch (e) {
      error = errorText(e)
    }
  }

  async function loadSources() {
    const seq = ++sourcesReqSeq
    sourceError = ''
    try {
      const res = await api.listCatalogSources()
      if (seq !== sourcesReqSeq) return
      officialSources = res.official
      extraSources = res.sources
    } catch (e) {
      if (seq !== sourcesReqSeq) return
      sourceError = errorText(e)
    }
  }

  $effect(() => {
    void loadApps()
  })

  $effect(() => {
    if (canCatalogSources) void loadSources()
  })

  function titleOf(app: InstalledApp): string {
    const t = app.manifest.title
    return typeof t === 'string' ? t : (t.en ?? app.id)
  }

  const permissionText = (app: InstalledApp, p: string) => {
    const label = describePermission($LL, p)
    return p === 'exec-argv' && app.manifest.execAllow?.length
      ? `${label} (${app.manifest.execAllow.join(', ')})`
      : label
  }

  function refusal(e: unknown): string {
    if (e instanceof ApiError) {
      const body = e.body as { error?: string; path?: string } | undefined
      const reason = [body?.error ?? e.message, body?.path].filter(Boolean).join(' ')
      return $LL.settingsAppRefused({ reason })
    }
    return errorText(e)
  }

  async function install(event: Event) {
    const input = event.currentTarget as HTMLInputElement
    const file = input.files?.[0]
    input.value = ''
    if (!file) return
    busy = true
    error = ''
    try {
      await api.installApp(file)
      await loadApps()
    } catch (e) {
      error = refusal(e)
    } finally {
      busy = false
    }
  }

  async function confirm(password: string) {
    const current = asking
    if (!current) return
    if (current.kind === 'addSource') {
      sourceError = ''
      try {
        const res = await api.addCatalogSource(current.url, password)
        sourcesReqSeq++
        officialSources = res.official
        extraSources = res.sources
        newSourceUrl = ''
      } catch (e) {
        if (accessProblem(e) !== null) throw e
        sourceError = refusal(e)
      }
      return
    }
    if (current.kind === 'removeSource') {
      sourceError = ''
      try {
        const res = await api.removeCatalogSource(current.url, password)
        sourcesReqSeq++
        officialSources = res.official
        extraSources = res.sources
      } catch (e) {
        if (accessProblem(e) !== null) throw e
        sourceError = refusal(e)
      }
      return
    }
    const { kind, app } = current
    if (kind === 'approve') await api.approveApp(app.id, app.sha256, app.manifest.permissions, password)
    else await api.removeApp(app.id, password)
    await loadApps()
    await onchange()
  }

  function requestAddSource() {
    const trimmed = newSourceUrl.trim()
    if (!trimmed) return
    asking = { kind: 'addSource', url: trimmed }
  }

  const message = $derived.by(() => {
    const current = asking
    if (!current) return ''
    if (current.kind === 'addSource') return current.url
    if (current.kind === 'removeSource') return $LL.settingsCatalogRemoveMessage({ url: current.url })
    const { app } = current
    const name = titleOf(app)
    if (current.kind === 'remove') return $LL.settingsAppRemoveMessage({ name })
    const asks = app.manifest.permissions.map((p) => permissionText(app, p))
    const what = asks.length ? $LL.settingsAppApproveMessage({ name, permissions: asks.join(', ') }) : $LL.settingsAppApproveBare({ name })
    return `${what} ${$LL.settingsAppApproveRisk()}`
  })
</script>

<Group title={$LL.settingsInstalledApps()}>
  {#each apps as app (app.id)}
    {@const title = titleOf(app)}
    <Row label={title} sub="{app.version} · {app.sha256.slice(0, 12)} · {app.manifest.permissions.map((p) => permissionText(app, p)).join(', ') || $LL.settingsAppNoPermissions()}">
      {#snippet leading()}<AppIcon glyph={app.manifest.glyph} tone={app.manifest.tone as IconTone} size={26} />{/snippet}
      {#if !app.approved_permissions}
        <Badge tone="warning" dot>{$LL.settingsAppWaiting()}</Badge>
        <Button size="sm" variant="tinted" onclick={() => (asking = { kind: 'approve', app })}>{$LL.settingsAppApprove()}</Button>
      {/if}
      <Button size="sm" variant="ghost" onclick={() => (asking = { kind: 'remove', app })}>{$LL.settingsAppRemove()}</Button>
    </Row>
  {/each}
  <Row label={$LL.settingsInstallApp()} sub={error || undefined}>
    <input bind:this={fileInput} type="file" class="hidden" accept=".fsba,application/gzip" onchange={install} />
    <Button size="sm" icon="upload" disabled={busy} onclick={() => fileInput?.click()}>{$LL.settingsInstallAppButton()}</Button>
  </Row>
</Group>

{#if canCatalogSources}
  <Group title={$LL.settingsCatalogSources()}>
    {#if officialSources[0]}
      <Row label={$LL.settingsCatalogOfficial()} sub={officialSources[0]} />
    {/if}
    {#each extraSources as src (src.url)}
      <Row label={src.url}>
        <Button size="sm" variant="ghost" onclick={() => (asking = { kind: 'removeSource', url: src.url })}>{$LL.settingsAppRemove()}</Button>
      </Row>
    {/each}
    <Row label={$LL.settingsCatalogAdd()} sub={sourceError || undefined}>
      <div class="flex flex-wrap items-center justify-end gap-2">
        <Input type="url" bind:value={newSourceUrl} placeholder={$LL.settingsCatalogAddPlaceholder()} />
        <Button size="sm" variant="tinted" disabled={!newSourceUrl.trim()} onclick={requestAddSource}>{$LL.settingsCatalogAdd()}</Button>
      </div>
    </Row>
  </Group>
{/if}

<ReauthDialog open={asking !== null} {message} onconfirm={confirm} onclose={() => (asking = null)} />
