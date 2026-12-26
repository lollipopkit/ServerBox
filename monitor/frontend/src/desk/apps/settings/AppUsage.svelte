<script lang="ts">
  /// What an installed app's backend used since the agent loaded it, and how
  /// often the agent runs its probes. Nothing before its first call, and
  /// nothing from an agent that does not count it.

  import { Group, Row } from '../../lk'
  import { LL } from '../../../i18n/i18n-svelte'
  import { api } from '../../../lib/api'
  import { fmtBytes, fmtMicros } from '../../../lib/format'
  import type { AppUsage } from '../../../types'

  const { id }: { id: string } = $props()
  let shown = $state<AppUsage | null>(null)

  $effect(() => {
    let gone = false
    shown = null
    api.appUsage(id).then(
      (usage) => {
        if (!gone) shown = usage
      },
      () => {},
    )
    return () => {
      gone = true
    }
  })
</script>

{#if shown?.usage}
  {@const { total, peak_memory } = shown.usage}
  <Group title={$LL.settingsAppUsage()}>
    <Row
      label={$LL.settingsAppUsageCpu()}
      sub={$LL.settingsAppUsageLongest({ time: fmtMicros(total.max_cpu_us) })}
      value={fmtMicros(total.cpu_us)}
    />
    <Row label={$LL.settingsAppUsageMemory()} value={fmtBytes(peak_memory)} />
    <Row
      label={$LL.settingsAppUsageCalls()}
      sub={total.unanswered ? $LL.settingsAppUsageUnanswered({ count: total.unanswered }) : undefined}
      value={String(total.calls)}
    />
    {#each shown.probes as probe (probe.id)}
      <Row
        label={probe.id}
        sub={$LL.settingsAppUsageEvery({ background: `${probe.background_secs}s`, focused: `${probe.focused_secs}s` })}
      />
    {/each}
  </Group>
{/if}
