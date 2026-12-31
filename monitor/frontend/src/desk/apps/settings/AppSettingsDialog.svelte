<script lang="ts">
  /// The settings an app's manifest declares (`settings`), as the agent keeps
  /// them: it checks what is entered, and says of a secret only that it is set.

  import { onDestroy } from 'svelte'
  import { Button, Dialog, Spinner } from '../../lk'
  import AppFields from '../../../components/AppFields.svelte'
  import { LL } from '../../../i18n/i18n-svelte'
  import { accessMessage, accessProblem } from '../../../lib/access'
  import { api, ApiError } from '../../../lib/api'
  import { appRefusalText } from '../../../lib/appFault'
  import { AppForm } from '../../../lib/appForm.svelte'
  import { errorText } from '../../../lib/errorText'
  import { servers } from '../../../lib/servers.svelte'

  interface Props {
    appId: string
    title: string
    onclose: () => void
  }

  const { appId, title, onclose }: Props = $props()

  const form = new AppForm([], true)
  let error = $state('')
  let busy = $state(false)
  let alive = true
  let loadSeq = 0
  let loadCtrl: AbortController | null = null
  let saveCtrl: AbortController | null = null

  onDestroy(() => {
    alive = false
    loadCtrl?.abort()
    saveCtrl?.abort()
    loadCtrl = null
    saveCtrl = null
  })

  $effect(() => {
    void servers.currentId
    void load(appId)
  })

  async function load(id: string) {
    loadCtrl?.abort()
    saveCtrl?.abort()
    saveCtrl = null
    busy = false
    const ac = new AbortController()
    loadCtrl = ac
    const seq = ++loadSeq
    const serverId = servers.currentId
    form.show([])
    error = ''
    try {
      const { settings } = await api.appSettings(id, ac.signal)
      if (!alive || ac.signal.aborted || seq !== loadSeq || id !== appId || servers.currentId !== serverId) return
      form.show(settings)
    } catch (e) {
      if (!alive || ac.signal.aborted || seq !== loadSeq || id !== appId || servers.currentId !== serverId) return
      error = accessProblem(e) !== null ? accessMessage(e, $LL) : errorText(e)
    } finally {
      if (loadCtrl === ac) loadCtrl = null
    }
  }

  async function save(event: SubmitEvent) {
    event.preventDefault()
    if (busy) return
    const serverId = servers.currentId
    const id = appId
    const ac = new AbortController()
    saveCtrl = ac
    busy = true
    error = ''
    form.problems = {}
    const expectedSecretKeys = form.fields.filter((f) => f.type === 'secret').map((f) => f.key)
    try {
      await api.saveAppSettings(id, form.values, ac.signal, expectedSecretKeys)
      if (!alive || ac.signal.aborted || id !== appId || servers.currentId !== serverId) return
      onclose()
    } catch (e) {
      if (!alive || ac.signal.aborted || id !== appId || servers.currentId !== serverId) return
      const body = e instanceof ApiError ? (e.body as { problems?: AppForm['problems']; error?: string } | undefined) : undefined
      if (body?.problems) {
        form.problems = body.problems
        const known = new Set(form.fields.map((f) => f.key))
        const unmatched = Object.entries(body.problems)
          .filter(([k]) => !known.has(k))
          .map(([k, p]) => `${k}: ${p}`)
        if (unmatched.length > 0) error = unmatched.join('\n')
      } else if (accessProblem(e) !== null) {
        error = accessMessage(e, $LL)
      } else if (e instanceof ApiError && e.status === 409 && (e.code === 'superseded' || body?.error === 'superseded')) {
        void load(id)
        error = appRefusalText(e, $LL)
      } else if (e instanceof ApiError && (e.status === 403 || e.status === 409)) {
        error = appRefusalText(e, $LL)
      } else {
        error = errorText(e)
      }
    } finally {
      if (saveCtrl === ac) {
        saveCtrl = null
        if (alive) busy = false
      }
    }
  }
</script>

<Dialog wide {title} {onclose}>
  <form id="app-settings" class="space-y-[13px]" onsubmit={save}>
    <AppFields {form} />
    {#if error}<p class="whitespace-pre-line text-[13px] text-(--color-danger)" role="alert">{error}</p>{/if}
  </form>
  {#snippet actions()}
    <Button variant="secondary" type="button" onclick={onclose}>{$LL.cancel()}</Button>
    <Button type="submit" form="app-settings" disabled={busy || form.fields.length === 0}>
      {#if busy}<Spinner size={16} />{/if}
      {$LL.save()}
    </Button>
  {/snippet}
</Dialog>
