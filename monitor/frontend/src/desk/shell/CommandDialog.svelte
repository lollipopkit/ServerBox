<script lang="ts">
  /// Runs one command of an installed app (`desk.command`): asks for its
  /// arguments, about one that loses something, and for sudo's password where
  /// the app needs it, then shows what it answers.

  import { onMount } from 'svelte'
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

  const close = () => (desk.command = null)

  onMount(() => {
    if (!asking) void go()
  })

  async function go() {
    if (busy) return
    busy = true
    error = ''
    form.problems = {}
    try {
      const given = sudo ? { password: password || null, remember } : undefined
      const { text } = await deskApi.runAppCommand(desk.entry, run.app.id, run.command.id, run.target, form.values, given)
      if (desk.command !== run) return
      if (text) said = text
      else close()
    } catch (e) {
      if (desk.command !== run) return
      const body = e instanceof ApiError ? (e.body as { problems?: AppForm['problems']; message?: string } | undefined) : undefined
      const code = e instanceof ApiError ? e.code : undefined
      asking = true
      if (body?.problems) form.problems = body.problems
      else if (code === 'permissionDenied' && body?.message === 'sudo') await askSudo()
      else error = code === 'sudo_rejected' ? $LL.storageSudoRejected() : errorText(e)
    } finally {
      busy = false
    }
  }

  async function askSudo() {
    sudo = await deskApi.sudoRemembered(desk.entry).catch(() => ({ remembered: false }))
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
      {#if error}<p class="text-[13px] text-(--color-danger)" role="alert">{error}</p>{/if}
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
