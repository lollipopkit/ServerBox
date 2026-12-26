<script lang="ts">
  /// Which of an app's commands agents may run (Agent mode, MCP clients), of
  /// those its manifest calls fit for one: the account's password with it, as
  /// for an approval.

  import { Button, Dialog, Input, Row, Spinner, Switch } from '../../lk'
  import { pick } from '../../../components/stack/text'
  import { LL, locale } from '../../../i18n/i18n-svelte'
  import { accessMessage } from '../../../lib/access'
  import { api } from '../../../lib/api'
  import type { InstalledApp, LocalizedText } from '../../../types'

  interface Props {
    app: InstalledApp
    onsaved: () => Promise<void>
    onclose: () => void
  }

  const { app, onsaved, onclose }: Props = $props()

  const words = (text: string | LocalizedText | undefined) => (typeof text === 'string' ? text : pick(text, $locale))
  const fit = $derived((app.manifest.commands ?? []).filter((c) => c.agent))
  // svelte-ignore state_referenced_locally
  let allowed = $state<Record<string, boolean>>(Object.fromEntries((app.agent_commands ?? []).map((id) => [id, true])))
  let password = $state('')
  let error = $state('')
  let busy = $state(false)

  async function save(event: SubmitEvent) {
    event.preventDefault()
    if (busy || !password) return
    busy = true
    error = ''
    try {
      await api.allowAppAgent(app.id, fit.map((c) => c.id).filter((id) => allowed[id]), password)
      await onsaved()
      onclose()
    } catch (e) {
      error = accessMessage(e, $LL)
    } finally {
      busy = false
    }
  }
</script>

<Dialog wide title={$LL.settingsAppAgent()} message={words(app.manifest.title)} {onclose}>
  <form id="app-agent" class="space-y-[13px]" onsubmit={save}>
    <div>
      {#each fit as command (command.id)}
        {@const label = words(command.title)}
        <Row {label} sub={words(command.description) || undefined}>
          <Switch {label} checked={allowed[command.id] === true} onchange={(on) => (allowed[command.id] = on)} />
        </Row>
      {/each}
    </div>
    <Input label={$LL.currentPassword()} type="password" autocomplete="current-password" bind:value={password} />
    {#if error}<p class="text-[13px] text-(--color-danger)" role="alert">{error}</p>{/if}
  </form>
  {#snippet actions()}
    <Button variant="secondary" type="button" onclick={onclose}>{$LL.cancel()}</Button>
    <Button type="submit" form="app-agent" disabled={busy || !password}>
      {#if busy}<Spinner size={16} />{/if}
      {$LL.save()}
    </Button>
  {/snippet}
</Dialog>
