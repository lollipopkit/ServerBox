<script lang="ts">
  /// Apps installed on this server's agent (`api::apps`): upload a
  /// package, approve what it asks for, remove it. Approving and removing ask
  /// the account's password. A change reaches this desk's Apps at once;
  /// other desks see it when they next start.

  import { AppIcon, Badge, Button, Group, Input, Row } from '../../lk'
  import { accessProblem } from '../../../lib/access'
  import { errorText } from '../../../lib/errorText'
  import { LL, locale } from '../../../i18n/i18n-svelte'
  import { pick } from '../../../components/stack/text'
  import { permissionText as describePermission } from '../../../lib/appPermissions'
  import { api, ApiError } from '../../../lib/api'
  import { appFaultText, appRefusalText } from '../../../lib/appFault'
  import { publisherKeyText } from '../../../lib/publisherKey'
  import type { InstalledApp } from '../../../types'
  import type { IconTone } from '../../lk/AppIcon.svelte'
  import { capabilitiesStore } from '../../../lib/capabilities.svelte'
  import { servers } from '../../../lib/servers.svelte'
  import ReauthDialog from '../../../components/ReauthDialog.svelte'
  import AppAgentDialog from './AppAgentDialog.svelte'
  import AppSettingsDialog from './AppSettingsDialog.svelte'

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
  let busyServerId = $state<string | null>(null)
  const busy = $derived(busyServerId === servers.currentId)
  let appsReqSeq = 0
  let sourcesReqSeq = 0
  let fileInput = $state<HTMLInputElement | null>(null)
  /// The app whose settings are open.
  let configuring = $state<InstalledApp | null>(null)
  /// The app whose commands for agents are open.
  let allowing = $state<InstalledApp | null>(null)
  let asking = $state<
    | { kind: 'approve'; app: InstalledApp }
    | { kind: 'remove'; app: InstalledApp }
    | { kind: 'rollback'; app: InstalledApp }
    | { kind: 'addSource'; url: string }
    | { kind: 'removeSource'; url: string }
    | null
  >(null)

  async function loadApps() {
    const seq = ++appsReqSeq
    error = ''
    try {
      const res = await api.listApps()
      if (seq !== appsReqSeq) return
      apps = res.apps
    } catch (e) {
      if (seq !== appsReqSeq) return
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
    void servers.currentId
    apps = []
    asking = null
    configuring = null
    allowing = null
    error = ''
    void loadApps()
  })

  $effect(() => {
    void servers.currentId
    sourcesReqSeq++
    officialSources = []
    extraSources = []
    sourceError = ''
    if (canCatalogSources) void loadSources()
  })

  /// Why nothing of [app] runs, when it does not.
  function offText(app: InstalledApp): string | undefined {
    if (app.revoked !== undefined) {
      const reason = typeof app.revoked === 'string' ? app.revoked : pick(app.revoked, $locale)
      return $LL.settingsAppRevokedReason({ reason })
    }
    return app.stopped && appFaultText(app.stopped.fault, $LL)
  }

  function titleOf(app: InstalledApp): string {
    const t = app.manifest.title
    return typeof t === 'string' ? t : (pick(t, $locale) || app.id)
  }

  const permissionText = (app: InstalledApp, p: string) => {
    const label = describePermission($LL, p)
    return p === 'exec-argv' && app.manifest.execAllow?.length
      ? `${label} (${app.manifest.execAllow.join(', ')})`
      : label
  }

  function refusal(e: unknown): string {
    return appRefusalText(e, $LL)
  }

  async function install(event: Event) {
    const input = event.currentTarget as HTMLInputElement
    const file = input.files?.[0]
    input.value = ''
    if (!file) return
    const serverId = servers.currentId
    busyServerId = serverId
    error = ''
    try {
      await api.installApp(file)
      if (servers.currentId !== serverId) return
      await loadApps()
    } catch (e) {
      if (servers.currentId !== serverId) return
      error = refusal(e)
    } finally {
      if (busyServerId === serverId) busyServerId = null
    }
  }

  async function resume(app: InstalledApp) {
    const serverId = servers.currentId
    busyServerId = serverId
    error = ''
    try {
      await api.resumeApp(app.id)
      if (servers.currentId !== serverId) return
      await loadApps()
      await onchange()
    } catch (e) {
      if (servers.currentId !== serverId) return
      error = errorText(e)
    } finally {
      if (busyServerId === serverId) busyServerId = null
    }
  }

  async function confirm(password: string) {
    const current = asking
    if (!current) return
    const serverId = servers.currentId
    if (current.kind === 'addSource') {
      sourceError = ''
      try {
        const res = await api.addCatalogSource(current.url, password)
        if (servers.currentId !== serverId) return
        sourcesReqSeq++
        officialSources = res.official
        extraSources = res.sources
        newSourceUrl = ''
      } catch (e) {
        if (servers.currentId !== serverId) return
        if (accessProblem(e) !== null) throw e
        sourceError = refusal(e)
      }
      return
    }
    if (current.kind === 'removeSource') {
      sourceError = ''
      try {
        const res = await api.removeCatalogSource(current.url, password)
        if (servers.currentId !== serverId) return
        sourcesReqSeq++
        officialSources = res.official
        extraSources = res.sources
      } catch (e) {
        if (servers.currentId !== serverId) return
        if (accessProblem(e) !== null) throw e
        sourceError = refusal(e)
      }
      return
    }
    const { kind, app } = current
    try {
      if (kind === 'approve') await api.approveApp(app.id, app.sha256, app.manifest.permissions, password)
      else if (kind === 'rollback') await api.rollbackApp(app.id, password, app.previous_version)
      else await api.removeApp(app.id, password)
    } catch (e) {
      if (accessProblem(e) !== null) throw e
      if (
        e instanceof ApiError &&
        (e.status === 409 || e.status === 404 || e.status === 403) &&
        servers.currentId === serverId
      ) {
        void loadApps()
      }
      throw new Error(refusal(e), { cause: e })
    }
    if (servers.currentId !== serverId) return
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
    if (current.kind === 'rollback') {
      return $LL.settingsAppRollbackMessage({ name, current: app.version, version: app.previous_version ?? '' })
    }
    const asks = app.manifest.permissions.map((p) => permissionText(app, p))
    const what = asks.length ? $LL.settingsAppApproveMessage({ name, permissions: asks.join(', ') }) : $LL.settingsAppApproveBare({ name })
    const signed = app.publisher_key ? ` (${publisherKeyText(app.publisher_key, $LL)})` : ''
    return `${what}${signed} ${$LL.settingsAppApproveRisk()}`
  })
</script>

<Group title={$LL.settingsInstalledApps()}>
  {#each apps as app (app.id)}
    {@const title = titleOf(app)}
    {@const about = `${app.version} · ${app.sha256.slice(0, 12)} · ${app.manifest.permissions.map((p) => permissionText(app, p)).join(', ') || $LL.settingsAppNoPermissions()}${app.publisher_key ? ` · ${publisherKeyText(app.publisher_key, $LL)}` : ''}`}
    <Row label={title} sub={offText(app) ?? about}>
      {#snippet leading()}<AppIcon glyph={app.manifest.glyph} tone={app.manifest.tone as IconTone} size={26} />{/snippet}
      {#if app.revoked !== undefined}
        <Badge tone="danger" dot>{$LL.settingsAppRevoked()}</Badge>
      {:else if !app.approved_permissions}
        <Badge tone="warning" dot>{$LL.settingsAppWaiting()}</Badge>
        <Button size="sm" variant="tinted" onclick={() => (asking = { kind: 'approve', app })}>{$LL.settingsAppApprove()}</Button>
      {:else if app.stopped}
        <Badge tone="danger" dot>{$LL.settingsAppStopped()}</Badge>
        <Button size="sm" variant="tinted" disabled={busy} onclick={() => resume(app)}>{$LL.settingsAppResume()}</Button>
      {/if}
      {#if app.manifest.settings?.length}
        <Button size="sm" variant="ghost" onclick={() => (configuring = app)}>{$LL.settingsAppSettings()}</Button>
      {/if}
      {#if app.approved_permissions && app.manifest.commands?.some((c) => c.agent)}
        <Button size="sm" variant="ghost" onclick={() => (allowing = app)}>{$LL.settingsAppAgent()}</Button>
      {/if}
      {#if app.previous_version}
        <Button size="sm" variant="ghost" onclick={() => (asking = { kind: 'rollback', app })}>{$LL.settingsAppRollback({ version: app.previous_version })}</Button>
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

{#if configuring}
  {#key `${servers.currentId}:${configuring.id}`}
    <AppSettingsDialog appId={configuring.id} title={titleOf(configuring)} onclose={() => (configuring = null)} />
  {/key}
{/if}

{#if allowing}
  {#key `${servers.currentId}:${allowing.id}`}
    <AppAgentDialog app={allowing} onsaved={loadApps} onclose={() => (allowing = null)} />
  {/key}
{/if}

<ReauthDialog open={asking !== null} {message} onconfirm={confirm} onclose={() => (asking = null)} />
