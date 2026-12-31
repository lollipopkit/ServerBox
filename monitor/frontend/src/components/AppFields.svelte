<script lang="ts">
  /// The fields of an [AppForm], one under another.

  import { IconButton, Input, Row, Select, Switch } from '../desk/lk'
  import { LL, locale } from '../i18n/i18n-svelte'
  import { problemText, type AppForm } from '../lib/appForm.svelte'
  import type { AppSetting, LocalizedText } from '../types'
  import { pick } from './stack/text'

  interface Props {
    form: AppForm
  }

  const { form }: Props = $props()

  const words = (text: string | LocalizedText | undefined) => (typeof text === 'string' ? text : pick(text, $locale))
  const problemOf = (f: AppSetting) => (form.problems[f.key] ? problemText(f, form.problems[f.key], $LL) : undefined)
</script>

{#each form.fields as f (f.key)}
  {@const label = words(f.title)}
  {@const hint = words(f.description) || undefined}
  {#if f.type === 'bool'}
    <div>
      <Row {label} sub={hint}>
        <Switch
          {label}
          checked={form.flags[f.key] === true}
          onchange={(on) => {
            form.flags[f.key] = on
            form.edited(f.key)
          }}
        />
      </Row>
      {#if problemOf(f)}
        <span class="lk-field__hint lk-field__hint--error">{problemOf(f)}</span>
      {/if}
    </div>
  {:else if f.type === 'select'}
    <div>
      <Select
        {label}
        bind:value={form.typed[f.key]}
        onchange={() => form.edited(f.key)}
        options={[
          ...(!f.required || form.typed[f.key] === '' ? [{ value: '', label: '—' }] : []),
          ...f.options.map((o) => ({ value: o.value, label: words(o.title) })),
        ]}
      />
      {#if problemOf(f) || hint}
        <span class="lk-field__hint" class:lk-field__hint--error={!!problemOf(f)}>{problemOf(f) ?? hint}</span>
      {/if}
    </div>
  {:else if f.type === 'secret'}
    <Input
      {label}
      {hint}
      type="password"
      autocomplete="off"
      placeholder={form.kept[f.key] ? $LL.settingsAppSettingSet() : undefined}
      maxlength={f.maxLength}
      error={problemOf(f)}
      bind:value={form.typed[f.key]}
      oninput={() => form.edited(f.key)}
    >
      {#snippet trailing()}
        {#if form.kept[f.key]}
          <IconButton icon="delete" label={$LL.settingsAppRemove()} size="sm" onclick={() => form.clearSecret(f.key)} />
        {/if}
      {/snippet}
    </Input>
  {:else}
    <Input
      {label}
      {hint}
      inputmode={f.type === 'number' ? 'decimal' : undefined}
      maxlength={f.type === 'string' ? f.maxLength : undefined}
      error={problemOf(f)}
      bind:value={form.typed[f.key]}
      oninput={() => form.edited(f.key)}
    />
  {/if}
{/each}
