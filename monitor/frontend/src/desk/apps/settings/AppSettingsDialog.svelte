<script lang="ts">
  /// The settings an app's manifest declares (`settings`), as the agent keeps
  /// them: it checks what is entered, and says of a secret only that it is set.

  import { Button, Dialog, Spinner } from '../../lk'
  import AppFields from '../../../components/AppFields.svelte'
  import { LL } from '../../../i18n/i18n-svelte'
  import { api, ApiError } from '../../../lib/api'
  import { AppForm } from '../../../lib/appForm.svelte'
  import { errorText } from '../../../lib/errorText'

  interface Props {
    appId: string
    title: string
    onclose: () => void
  }

  const { appId, title, onclose }: Props = $props()

  const form = new AppForm()
  let error = $state('')
  let busy = $state(false)

  $effect(() => {
    void load(appId)
  })

  async function load(id: string) {
    try {
      const { settings } = await api.appSettings(id)
      if (id === appId) form.show(settings)
    } catch (e) {
      if (id === appId) error = errorText(e)
    }
  }

  async function save(event: SubmitEvent) {
    event.preventDefault()
    if (busy) return
    busy = true
    error = ''
    form.problems = {}
    try {
      await api.saveAppSettings(appId, form.values)
      onclose()
    } catch (e) {
      const body = e instanceof ApiError ? (e.body as { problems?: AppForm['problems'] } | undefined) : undefined
      if (body?.problems) form.problems = body.problems
      else error = errorText(e)
    } finally {
      busy = false
    }
  }
</script>

<Dialog wide {title} {onclose}>
  <form id="app-settings" class="space-y-[13px]" onsubmit={save}>
    <AppFields {form} />
    {#if error}<p class="text-[13px] text-(--color-danger)" role="alert">{error}</p>{/if}
  </form>
  {#snippet actions()}
    <Button variant="secondary" type="button" onclick={onclose}>{$LL.cancel()}</Button>
    <Button type="submit" form="app-settings" disabled={busy || form.fields.length === 0}>
      {#if busy}<Spinner size={16} />{/if}
      {$LL.save()}
    </Button>
  {/snippet}
</Dialog>
