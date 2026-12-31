<script lang="ts">
  /// Runs one command of an installed app (`desk.command`): asks for its
  /// arguments, about one that loses something, and for sudo's password where
  /// the app needs it, then shows what it answers.

  import { onDestroy, onMount } from 'svelte'
  import AppFields from '../../components/AppFields.svelte'
  import { pick } from '../../components/stack/text'
  import { LL, locale } from '../../i18n/i18n-svelte'
  import { ApiError } from '../../lib/api'
  import { AppForm, argumentFields } from '../../lib/appForm.svelte'
  import { errorText } from '../../lib/errorText'
  import { deskApi } from '../deskApi'
  import { useDesk, type CommandRun } from '../deskState.svelte'
  import { Button, Checkbox, Dialog, Input, Spinner } from '../lk'

  interface Props {
    run: CommandRun
  }

  const { run }: Props = $props()
  const desk = useDesk()

  const words = (text: string | Record<string, string> | undefined) => (typeof text === 'string' ? text : pick(text, $locale))
  // A run is one dialog's (`Desk.svelte` keys it).
  // svelte-ignore state_referenced_locally
  const form = new AppForm(argumentFields(run.command.args))
  // svelte-ignore state_referenced_locally
  let asking = $state(run.command.destructive === true || form.fields.length > 0)
  let busy = $state(false)
  let error = $state('')
  let said = $state<string | null>(null)
  /// Asked for once the app turned out to need it.
  let sudo = $state<{ remembered: boolean } | null>(null)
  let password = $state('')
  let remember = $state(false)
  let controller: AbortController | null = null

  const close = () => {
    controller?.abort()
    controller = null
    desk.command = null
  }

  onMount(() => {
    if (!asking) void go()
  })

  onDestroy(() => {
    controller?.abort()
    controller = null
  })

  async function go() {
    if (busy) return
    busy = true
    error = ''
    form.problems = {}
    const ac = new AbortController()
    controller = ac
    try {
      const given = sudo ? { password: password || null, remember } : undefined
      const { text } = await deskApi.runAppCommand(
        desk.entry,
        run.app.id,
        run.command.id,
        run.target,
        form.values,
        given,
        ac.signal,
      )
      if (ac.signal.aborted || desk.command !== run) return
      if (text) said = text
      else close()
    } catch (e) {
      if (ac.signal.aborted || desk.command !== run) return
      const body =
        e instanceof ApiError
          ? (e.body as { problems?: AppForm['problems']; message?: string; error?: string } | undefined)
          : undefined
      const code = e instanceof ApiError ? (e.code ?? body?.error) : undefined
      asking = true
      if (body?.problems) {
        form.problems = body.problems
        const known = new Set(form.fields.map((f) => f.key))
        const unmatched = Object.entries(body.problems)
          .filter(([k]) => !known.has(k))
          .map(([k, p]) => `${k}: ${p}`)
        if (unmatched.length > 0) error = unmatched.join('\n')
      } else if (code === 'permissionDenied' && body?.message === 'sudo') {
        await askSudo(ac.signal)
      } else if (code === 'sudo_rejected') {
        if (sudo) sudo = { ...sudo, remembered: false }
        error = $LL.storageSudoRejected()
      } else if (code === 'sudo_unavailable') {
        error = $LL.storageSudoUnavailable()
      } else {
        error = errorText(e)
      }
    } finally {
      if (controller === ac) controller = null
      busy = false
    }
  }

  async function askSudo(signal: AbortSignal) {
    const res = await deskApi.sudoRemembered(desk.entry, signal).catch(() => ({ remembered: false }))
    if (signal.aborted || desk.command !== run) return
    sudo = res
  }

  function submit(event: SubmitEvent) {
    event.preventDefault()
    void go()
  }
</script>

<Dialog wide title={words(run.command.title)} message={asking && said === null ? words(run.command.description) : undefined} onclose={close}>
  {#if said !== null}
    <p class="whitespace-pre-wrap break-words text-[13px]">{said}</p>
  {:else if asking}
    <form id="app-command" class="space-y-[13px]" onsubmit={submit}>
      <AppFields {form} />
      {#if sudo}
        <Input
          label={$LL.storageSudoPassword()}
          type="password"
          autocomplete="off"
          hint={sudo.remembered ? $LL.deskAppSudoRemembered() : undefined}
          bind:value={password}
        />
        {#if password}<Checkbox bind:checked={remember} label={$LL.deskAppSudoRemember()} />{/if}
      {/if}
      {#if error}<p class="whitespace-pre-line text-[13px] text-(--color-danger)" role="alert">{error}</p>{/if}
    </form>
  {:else}
    <Spinner />
  {/if}
  {#snippet actions()}
    {#if said !== null}
      <Button onclick={close}>{$LL.close()}</Button>
    {:else}
      <Button variant="secondary" type="button" onclick={close}>{$LL.cancel()}</Button>
      {#if asking}
        <Button type="submit" form="app-command" variant={run.command.destructive ? 'destructive' : 'primary'} disabled={busy}>
          {#if busy}<Spinner size={16} />{/if}
          {$LL.confirm()}
        </Button>
      {/if}
    {/if}
  {/snippet}
</Dialog>
