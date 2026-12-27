<script lang="ts">
  /// The MCP servers whose tools Agent mode's tasks get (`/agent/mcp`), a
  /// page over Settings → Agent. Each server is its address and the headers
  /// sent with it (a token): a header's value is written, never shown again.
  /// What each one is doing (connected, its tools, why not) is the agent's
  /// answer to the last read or save. Deployed apps' servers come on their
  /// own; an admin turns one off or gives the token it asks for.

  import { Badge, Button, Group, IconButton, Input, Row, Spinner, Switch } from '../../lk'
  import { errorText } from '../../../lib/errorText'
  import { rewrite } from '../../../lib/rewrite'
  import { useScope } from '../../../lib/scope.svelte'
  import ReadFailed from './ReadFailed.svelte'
  import SettingsPage from './SettingsPage.svelte'
  import { LL, locale } from '../../../i18n/i18n-svelte'
  import { agentApi, type AppMcpServer, type AppMcpWrite, type McpServer, type McpServerWrite, type McpView } from '../../../lib/agentApi'
  import { pick } from '../../../components/stack/text'
  import { ApiError } from '../../../lib/api'
  import { servers } from '../../../lib/servers.svelte'

  interface Props {
    onback: () => void
  }

  const { onback }: Props = $props()
  const { stale, signal } = useScope()

  let loading = $state(true)
  let saving = $state(false)
  let error = $state<string | null>(null)
  let view = $state<McpView | null>(null)
  let loadSeq = 0
  /// The server whose tools are listed.
  let open = $state<string | null>(null)
  /// A server being added.
  let name = $state('')
  let url = $state('')
  let header = $state('Authorization')
  let token = $state('')

  function reason(e: unknown): string {
    if (e instanceof ApiError) return (e.body?.reason as string | undefined) ?? e.message
    return errorText(e)
  }

  async function load() {
    const entry = servers.current
    if (!entry) return
    const seq = ++loadSeq
    loading = true
    error = null
    view = null
    signingIn = null
    try {
      const next = await agentApi.mcp(entry)
      if (seq !== loadSeq || stale(entry.id)) return
      view = next
    } catch (e) {
      if (seq === loadSeq && !stale(entry.id)) error = reason(e)
    } finally {
      if (seq === loadSeq && !stale(entry.id)) loading = false
    }
  }

  $effect(() => {
    void servers.currentId
    void load()
  })

  /// A server as it is, headers kept: what a change starts from.
  const same = (s: McpServer): McpServerWrite => ({ name: s.name, url: s.url, enabled: s.enabled })

  /// The servers with [change] made in the one of [id].
  const changed = (id: string, change: Partial<McpServerWrite>) => (now: McpServer[]) =>
    now.map((s) => (s.id === id ? { ...same(s), ...change } : same(s)))

  async function save(change: (now: McpServer[]) => McpServerWrite[]): Promise<boolean> {
    const entry = servers.current
    // The list saved is the whole of it: made from none, it would drop them all.
    if (!entry || saving || !view) return false
    saving = true
    error = null
    try {
      const saved = await rewrite(
        view,
        () => agentApi.mcp(entry),
        (now) => agentApi.saveMcp(entry, change(now.servers), now.revision),
      )
      if (stale(entry.id)) return false
      view = saved
      return true
    } catch (e) {
      if (!stale(entry.id)) error = reason(e)
      return false
    } finally {
      if (!stale(entry.id)) saving = false
    }
  }

  async function add() {
    const s: McpServerWrite = { name: name.trim(), url: url.trim(), enabled: true }
    if (header.trim() && token) s.headers = { [header.trim()]: token }
    if (await save((now) => [...now.map(same), s])) {
      name = url = token = ''
      header = 'Authorization'
    }
  }

  const status = (id: string) => view?.status.find((s) => s.id === id)

  async function saveApp(a: AppMcpServer, w: AppMcpWrite) {
    const entry = servers.current
    if (!entry || saving || !view) return
    saving = true
    error = null
    try {
      const saved = await agentApi.saveAppMcp(entry, a.stack, a.index, w)
      if (stale(entry.id)) return
      view = saved
    } catch (e) {
      if (!stale(entry.id)) error = reason(e)
    } finally {
      if (!stale(entry.id)) saving = false
    }
  }

  function publisher(a: AppMcpServer): string {
    if (a.publisher === 'community') return $LL.settingsAgentMcpCommunity()
    if (a.publisher === 'official') return $LL.settingsAgentMcpOfficial()
    return $LL.settingsAgentMcpBuiltin()
  }

  /// A sign-in under way: the server's id, until it connects or 3 minutes pass.
  let signingIn = $state<string | null>(null)

  /// Signs in to the server at [url] with OAuth: its authorization page in a
  /// tab of its own (opened at once, so no popup blocker takes it), coming
  /// back to the agent; then this page asks until it is connected.
  async function signIn(id: string, url: string) {
    const entry = servers.current
    if (!entry) return
    // Open `about:blank` synchronously so popup blockers allow it, and clear
    // `opener` immediately without passing `noopener` (which would return null).
    const tab = window.open('about:blank', '_blank')
    if (tab) tab.opener = null
    error = null
    signingIn = id
    let navigated = false
    try {
      const origin = new URL(entry.url || window.location.origin).origin
      const { authorizeUrl } = await agentApi.mcpSignIn(entry, url, origin)
      if (stale(entry.id)) {
        tab?.close()
        return
      }
      const parsed = new URL(authorizeUrl)
      if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') {
        throw new Error(`Refusing non-HTTP(S) OAuth URL scheme: ${parsed.protocol}`)
      }
      if (tab && !tab.closed) {
        tab.opener = null
        tab.location.href = parsed.href
      } else {
        window.open(parsed.href, '_blank', 'noopener,noreferrer')
      }
      navigated = true
      for (let waited = 0; waited < 180 && signingIn === id; waited += 3) {
        await new Promise<void>((resolve) => {
          const onAbort = () => {
            clearTimeout(timer)
            resolve()
          }
          const timer = setTimeout(() => {
            signal.removeEventListener('abort', onAbort)
            resolve()
          }, 3000)
          signal.addEventListener('abort', onAbort, { once: true })
        })
        if (stale(entry.id)) return
        const next = await agentApi.mcp(entry)
        if (stale(entry.id)) return
        view = next
        if (next.status.find((s) => s.id === id)?.connected) break
      }
    } catch (e) {
      if (!navigated) tab?.close()
      if (!stale(entry.id)) error = reason(e)
    } finally {
      if (!stale(entry.id) && signingIn === id) signingIn = null
    }
  }

  async function signOut(url: string) {
    const entry = servers.current
    if (!entry || saving) return
    saving = true
    error = null
    try {
      const saved = await agentApi.mcpSignOut(entry, url)
      if (stale(entry.id)) return
      view = saved
    } catch (e) {
      if (!stale(entry.id)) error = reason(e)
    } finally {
      if (!stale(entry.id)) saving = false
    }
  }

  /// Why an app's server is not connected, in words.
  function waiting(error: string | undefined): string | undefined {
    if (error === 'needsToken') return $LL.settingsAgentMcpNeedsToken()
    if (error === 'needsSignIn') return $LL.settingsAgentMcpNeedsSignIn()
    return error
  }
</script>

{#snippet oauth(id: string, url: string, error: string | undefined)}
  {#if view?.signedIn?.includes(id)}
    <IconButton icon="logout" label={$LL.settingsAgentMcpSignOut()} disabled={saving} onclick={() => void signOut(url)} />
  {:else if error === 'needsSignIn'}
    <Button size="sm" icon="login" disabled={signingIn !== null} onclick={() => void signIn(id, url)}>
      {signingIn === id ? $LL.settingsAgentMcpSigningIn() : $LL.settingsAgentMcpSignIn()}
    </Button>
  {/if}
{/snippet}

<SettingsPage title={$LL.settingsAgentMcp()} back={onback} description={$LL.settingsAgentMcpAbout()}>
  {#snippet actions()}
    {#if saving}<Spinner size="sm" />{/if}
  {/snippet}

  {#if loading}
    <div class="grid place-items-center py-[34px]"><Spinner /></div>
  {:else if !view}
    <ReadFailed {error} onretry={() => void load()} />
  {:else}
    {#if error}<p class="px-[2px] text-[13px] break-all text-(--color-danger)">{error}</p>{/if}

    {#each view.servers as s (s.id)}
      {@const st = status(s.id)}
      <Group title={s.name}>
        <Row label={s.url} mono sub={s.headers.length ? $LL.settingsAgentMcpHeaders({ names: s.headers.join(', ') }) : undefined}>
          <Switch
            label={$LL.settingsAgentMcpEnabled()}
            checked={s.enabled}
            disabled={saving}
            onchange={(on) => void save(changed(s.id, { enabled: on }))}
          />
        </Row>
        {#if s.enabled}
          <Row
            label={$LL.settingsAgentMcpStatus()}
            sub={st?.connected ? undefined : waiting(st?.error)}
            onclick={st?.connected ? () => (open = open === s.id ? null : s.id) : undefined}
          >
            {@render oauth(s.id, s.url, st?.error)}
            {#if st?.connected}
              <Badge tone="success">{$LL.settingsAgentMcpTools({ n: st.tools.length })}</Badge>
            {:else}
              <Badge tone="danger">{$LL.settingsAgentMcpOffline()}</Badge>
            {/if}
          </Row>
          {#if open === s.id && st}
            {#each st.tools as t (t.name)}
              <Row label={t.title ?? t.name} mono={!t.title} sub={t.description}>
                {#if t.readOnly}<Badge>{$LL.settingsAgentMcpReadOnly()}</Badge>{/if}
              </Row>
            {/each}
          {/if}
        {/if}
        <div class="flex flex-wrap items-center gap-[9px] px-[13px] py-[9px]">
          <Input
            class="min-w-[180px] flex-1"
            type="password"
            autocomplete="off"
            placeholder={$LL.settingsAgentMcpReplaceToken({ header: s.headers[0] ?? 'Authorization' })}
            disabled={saving}
            onchange={(e: Event) => {
              const v = (e.currentTarget as HTMLInputElement).value
              if (v) void save(changed(s.id, { headers: { [s.headers[0] ?? 'Authorization']: v } }))
            }}
          />
          <IconButton
            icon="delete"
            label={$LL.settingsAgentMcpRemove()}
            disabled={saving}
            onclick={() => void save((now) => now.filter((x) => x.id !== s.id).map(same))}
          />
        </div>
      </Group>
    {:else}
      <p class="px-[2px] text-[13px] text-(--text-tertiary)">{$LL.settingsAgentMcpEmpty()}</p>
    {/each}

    {#if view.apps.length}
      <Group title={$LL.settingsAgentMcpApps()}>
        <p class="px-[13px] pt-[9px] text-[12px] text-(--text-secondary)">{$LL.settingsAgentMcpAppsAbout()}</p>
        {#each view.apps as a (a.id)}
          {@const st = status(a.id)}
          <Row label={a.title} sub={a.publisher === 'builtin' ? a.url : (a.source ?? a.url)} mono={false}>
            <Badge tone={a.publisher === 'community' ? 'warning' : undefined}>{publisher(a)}</Badge>
            <Switch
              label={$LL.settingsAgentMcpEnabled()}
              checked={a.enabled}
              disabled={saving}
              onchange={(on) => void saveApp(a, { enabled: on })}
            />
          </Row>
          {#if a.enabled}
            <Row
              label={$LL.settingsAgentMcpStatus()}
              sub={st?.connected ? undefined : waiting(st?.error)}
              onclick={st?.connected ? () => (open = open === a.id ? null : a.id) : undefined}
            >
              {@render oauth(a.id, a.url, st?.error)}
              {#if st?.connected}
                <Badge tone="success">{$LL.settingsAgentMcpTools({ n: st.tools.length })}</Badge>
              {:else}
                <Badge tone="danger">{$LL.settingsAgentMcpOffline()}</Badge>
              {/if}
            </Row>
            {#if open === a.id && st}
              {#each st.tools as t (t.name)}
                <Row label={t.title ?? t.name} mono={!t.title} sub={t.description}>
                  {#if t.readOnly}<Badge>{$LL.settingsAgentMcpReadOnly()}</Badge>{/if}
                </Row>
              {/each}
            {/if}
            {#if a.credential.kind === 'asked'}
              {@const asked = a.credential}
              <div class="flex flex-col gap-[6px] px-[13px] py-[9px]">
                <p class="text-[12px] text-(--text-secondary)">{pick(asked.hint, $locale)}</p>
                <div class="flex flex-wrap items-center gap-[9px]">
                  <Input
                    class="min-w-[180px] flex-1"
                    type="password"
                    autocomplete="off"
                    placeholder={asked.given ? $LL.settingsAgentMcpReplaceAppToken() : $LL.settingsAgentMcpAppToken()}
                    disabled={saving}
                    onchange={(e: Event) => {
                      const v = (e.currentTarget as HTMLInputElement).value.trim()
                      if (v) void saveApp(a, { token: v })
                    }}
                  />
                  {#if asked.given}
                    <IconButton
                      icon="key_off"
                      label={$LL.settingsAgentMcpForgetToken()}
                      disabled={saving}
                      onclick={() => void saveApp(a, { token: null })}
                    />
                  {/if}
                </div>
              </div>
            {/if}
          {/if}
        {/each}
      </Group>
    {/if}

    <Group title={$LL.settingsAgentMcpAdd()}>
      <div class="flex flex-col gap-[11px] px-[13px] py-[13px]">
        <Input label={$LL.settingsAgentMcpName()} placeholder="Home Assistant" bind:value={name} />
        <Input label={$LL.settingsAgentMcpUrl()} mono placeholder="https://example.com/mcp" bind:value={url} hint={$LL.settingsAgentMcpUrlHint()} />
        <div class="flex flex-wrap gap-[11px]">
          <Input class="w-[160px]" label={$LL.settingsAgentMcpHeader()} mono bind:value={header} />
          <Input class="min-w-[180px] flex-1" label={$LL.settingsAgentMcpToken()} type="password" autocomplete="off" bind:value={token} />
        </div>
        <div>
          <Button variant="primary" icon="add" disabled={saving || !name.trim() || !url.trim()} onclick={add}>{$LL.settingsAgentMcpAdd()}</Button>
        </div>
      </div>
    </Group>
  {/if}
</SettingsPage>
