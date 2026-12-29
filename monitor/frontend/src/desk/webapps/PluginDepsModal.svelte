<script lang="ts">
  /// Host-mediated plugin dependency inspection & installation modal for Monitor Desk.
  import { untrack } from 'svelte'
  import { LL } from '../../i18n/i18n-svelte'
  import { errorText } from '../../lib/errorText'
  import type { AppDepCheckReport, AppDepInstallPlan, AppDepItem } from '../deskApi'
  import Button from '../lk/Button.svelte'

  interface Props {
    title: string
    report: AppDepCheckReport
    preselectTools?: string[]
    onplan: (tools: string[]) => Promise<AppDepInstallPlan>
    oninstall: (tools: string[], displayCmd: string, expectedPackages: string[]) => void
    onclose: () => void
  }

  let { title, report, preselectTools = [], onplan, oninstall, onclose }: Props = $props()

  let selectedTools = $state<string[]>([])
  let plannedTools = $state<string[]>([])
  let planLoading = $state(false)
  let plan = $state<AppDepInstallPlan | null>(null)
  let planErr = $state<string | null>(null)
  let copiedKey = $state<string | null>(null)
  let planSeq = 0

  function sameTools(a: string[], b: string[]): boolean {
    if (a.length !== b.length) return false
    return a.every((v, idx) => v === b[idx])
  }

  let planMatchesSelection = $derived(!planLoading && sameTools(plannedTools, selectedTools))

  function isSelectable(item: AppDepItem): boolean {
    if (item.status.kind !== 'missing') return false
    if (item.groupSatisfied) return false
    if (item.packages.length === 0) return false
    if (item.manualOnly && report.host.canAutoInstall) return false
    return true
  }

  function initialSelection(): string[] {
    const picked: string[] = []
    if (preselectTools.length > 0) {
      const seenPreGroups: string[] = []
      for (const tool of preselectTools) {
        const found = report.items.find((i) => i.tool === tool)
        if (!found || !isSelectable(found)) continue
        if (found.group) {
          if (seenPreGroups.includes(found.group)) continue
          seenPreGroups.push(found.group)
          const preferred =
            report.items.find(
              (x) =>
                x.group === found.group &&
                preselectTools.includes(x.tool) &&
                x.recommended &&
                isSelectable(x),
            ) ?? found
          if (!picked.includes(preferred.tool)) picked.push(preferred.tool)
        } else if (!picked.includes(tool)) {
          picked.push(tool)
        }
      }
      if (picked.length > 0) return picked
    }
    const seenGroups: string[] = []
    for (const item of report.items) {
      if (!isSelectable(item)) continue
      if (item.group) {
        if (seenGroups.includes(item.group)) continue
        seenGroups.push(item.group)
        const preferred =
          report.items.find((x) => x.group === item.group && x.recommended && isSelectable(x)) ??
          item
        picked.push(preferred.tool)
      } else {
        picked.push(item.tool)
      }
    }
    return picked
  }

  async function refreshPlan(tools: string[]) {
    const seq = ++planSeq
    const snapshot = [...tools]
    if (snapshot.length === 0) {
      planLoading = false
      plannedTools = []
      plan = null
      planErr = null
      return
    }
    planLoading = true
    planErr = null
    try {
      const next = await onplan(snapshot)
      if (seq !== planSeq) return
      plan = next
      plannedTools = snapshot
      planLoading = false
      planErr = null
    } catch (e) {
      if (seq !== planSeq) return
      plan = null
      plannedTools = []
      planLoading = false
      planErr = errorText(e)
    }
  }

  $effect(() => {
    // Re-initialize selection whenever report or preselectTools changes.
    void report
    void preselectTools
    untrack(() => {
      const init = initialSelection()
      selectedTools = init
      void refreshPlan(init)
    })
  })

  function toggleItem(item: AppDepItem) {
    if (!isSelectable(item)) return
    let next: string[]
    if (item.group) {
      const alreadySelected = selectedTools.includes(item.tool)
      next = selectedTools.filter((t) => {
        const other = report.items.find((x) => x.tool === t)
        return other?.group !== item.group
      })
      // Allow deselecting an optional grouped item; required groups stay radio-selected.
      if (!(alreadySelected && !item.required)) {
        next.push(item.tool)
      }
    } else if (selectedTools.includes(item.tool)) {
      next = selectedTools.filter((t) => t !== item.tool)
    } else {
      next = [...selectedTools, item.tool]
    }
    selectedTools = next
    void refreshPlan(next)
  }

  async function copyCommand(text: string, key: string) {
    try {
      await navigator.clipboard.writeText(text)
      copiedKey = key
      setTimeout(() => {
        if (copiedKey === key) copiedKey = null
      }, 1600)
    } catch {
      // Ignore clipboard permission errors in restricted contexts.
    }
  }

  let sortedItems = $derived.by(() => {
    const rank = (x: AppDepItem) => {
      if (x.status.kind === 'outdated' && x.required) return 0
      if (x.status.kind === 'missing' && x.required && !x.groupSatisfied) return 1
      if (x.status.kind === 'missing' && !x.manualOnly && !x.groupSatisfied) return 2
      if (x.status.kind === 'missing' && x.manualOnly && !x.groupSatisfied) return 3
      if (x.status.kind === 'outdated') return 4
      return 5
    }
    return [...report.items].sort((a, b) => rank(a) - rank(b))
  })

  let dialogEl = $state<HTMLDivElement | null>(null)

  $effect(() => {
    dialogEl?.focus()
  })

  function handleDialogKeydown(e: KeyboardEvent) {
    if (e.key === 'Escape') {
      e.stopPropagation()
      onclose()
    }
  }
</script>

<div class="deps-backdrop">
  <div
    bind:this={dialogEl}
    class="deps-modal"
    role="dialog"
    aria-modal="true"
    aria-labelledby="deps-modal-title"
    tabindex="-1"
    onkeydown={handleDialogKeydown}
  >
    <div class="deps-head">
      <strong id="deps-modal-title">{$LL.deskDeps()} · {title}</strong>
      <Button variant="ghost" onclick={onclose}>✕</Button>
    </div>

    <div class="deps-env">
      <span class="deps-distro">{report.host.distroName}</span>
      {#if report.host.packageManager}
        <span class="deps-pill primary mono">{report.host.packageManager}</span>
      {/if}
      <span class="deps-pill mono">{report.host.isRoot ? 'root' : 'sudo'}</span>
      {#if !report.host.canAutoInstall}
        <span class="deps-pill warn">{$LL.deskDepsManualOnly()}</span>
      {/if}
    </div>

    <div class="deps-list">
      {#if sortedItems.length === 0}
        <p class="deps-empty">{$LL.deskDepsAllInstalled()}</p>
      {:else}
        {#snippet rowContent(item: AppDepItem, selectable: boolean, checked: boolean, showInlineCmd: boolean)}
          <div
            class="deps-check"
            class:radio={Boolean(item.group)}
            class:checked={checked || item.status.kind === 'installed'}
            class:installed={item.status.kind === 'installed'}
            class:readonly={!selectable}
          >
            {#if checked || item.status.kind === 'installed'}✓{/if}
          </div>
          <div class="deps-info">
            <div class="deps-row-top">
              <span class="deps-tool">{item.tool}</span>
              {#if item.packages.length > 0}
                <span class="deps-pkg">({item.packages.join(', ')})</span>
              {/if}
              {#if item.recommended && item.status.kind !== 'installed'}
                <span class="deps-pill primary">{$LL.deskDepsRecommended()}</span>
              {/if}
              <span class="deps-spacer"></span>
              {#if item.status.kind === 'installed'}
                <span class="deps-pill ok">{$LL.deskDepsInstalled()}</span>
              {:else if item.status.kind === 'outdated'}
                <span class="deps-pill danger">{$LL.deskDepsOutdated()}</span>
              {:else if item.manualOnly}
                <span class="deps-pill">{$LL.deskDepsManual()}</span>
              {:else if item.required && !item.groupSatisfied}
                <span class="deps-pill warn">{$LL.deskDepsRequired()}</span>
              {:else}
                <span class="deps-pill">{$LL.deskDepsOptional()}</span>
              {/if}
            </div>
            {#if item.purpose}
              <div class="deps-purpose">{item.purpose}</div>
            {/if}
            {#if item.note}
              <div class="deps-note" class:danger={item.status.kind === 'outdated'}>
                {item.note}
              </div>
            {/if}
            {#if !selectable && showInlineCmd && item.manualCommand}
              <div class="deps-inline-cmd">
                <code>{item.manualCommand}</code>
                <Button
                  variant="ghost"
                  onclick={(e: MouseEvent) => {
                    e.stopPropagation()
                    void copyCommand(item.manualCommand!, `inline:${item.tool}`)
                  }}
                >
                  {copiedKey === `inline:${item.tool}` ? $LL.deskDepsCopied() : $LL.deskDepsCopy()}
                </Button>
              </div>
            {/if}
          </div>
        {/snippet}
        {#each sortedItems as item (item.tool)}
          {@const selectable = isSelectable(item)}
          {@const checked = selectedTools.includes(item.tool)}
          {@const showInlineCmd =
            (item.status.kind === 'outdated' || (item.manualOnly && report.host.canAutoInstall)) &&
            Boolean(item.manualCommand)}
          {#if selectable}
            <button
              type="button"
              class="deps-row"
              class:selected={checked}
              aria-pressed={checked}
              onclick={() => toggleItem(item)}
            >
              {@render rowContent(item, selectable, checked, showInlineCmd)}
            </button>
          {:else}
            <div class="deps-row disabled">
              {@render rowContent(item, selectable, checked, showInlineCmd)}
            </div>
          {/if}
        {/each}
      {/if}
    </div>

    {#if plan && plan.displayCommand && planMatchesSelection}
      <div class="deps-cmd-box">
        <div class="deps-cmd-hdr">
          <span>
            {$LL.deskDepsCommand()}
            {#if plannedTools.length > plan.packages.length && plan.packages.length > 0}
              <span class="deps-pill primary">{$LL.deskDepsDeduplicated({ count: plan.packages.length })}</span>
            {/if}
          </span>
          <Button variant="ghost" onclick={() => void copyCommand(plan!.displayCommand, 'plan')}>
            {copiedKey === 'plan' ? $LL.deskDepsCopied() : $LL.deskDepsCopy()}
          </Button>
        </div>
        <pre class="deps-cmd-pre">{plan.displayCommand}</pre>
      </div>
    {/if}

    {#if planErr}
      <p class="deps-err">{planErr}</p>
    {/if}

    <div class="deps-actions">
      <Button variant="ghost" onclick={onclose}>{$LL.cancel()}</Button>
      {#if plan && plan.canAutoInstall && plan.packages.length > 0}
        <Button
          variant="primary"
          disabled={!planMatchesSelection}
          onclick={() => oninstall([...plannedTools], plan!.displayCommand, [...plan!.packages])}
        >
          {$LL.deskDepsInstallCount({ count: plan.packages.length })}
        </Button>
      {:else if plan && plan.displayCommand}
        <Button
          variant="primary"
          disabled={!planMatchesSelection}
          onclick={() => void copyCommand(plan!.displayCommand, 'plan')}
        >
          {copiedKey === 'plan' ? $LL.deskDepsCopied() : $LL.deskDepsCopy()}
        </Button>
      {:else}
        <Button variant="primary" disabled={planLoading} onclick={onclose}>{$LL.mcpOk()}</Button>
      {/if}
    </div>
  </div>
</div>

<style>
  .deps-backdrop {
    position: absolute;
    inset: 0;
    background: var(--scrim);
    display: flex;
    align-items: center;
    justify-content: center;
    z-index: 45;
    padding: var(--space-11);
    box-sizing: border-box;
  }

  .deps-modal {
    width: min(560px, 100%);
    max-height: 100%;
    outline: none;
    background: var(--surface-window);
    border: 1px solid var(--border-strong);
    border-radius: var(--radius-card);
    padding: var(--space-13);
    box-sizing: border-box;
    display: flex;
    flex-direction: column;
    gap: var(--space-11);
    box-shadow: var(--shadow-popover);
  }

  .deps-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-9);
    font-size: var(--text-15);
  }

  .deps-env {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: var(--space-7);
    padding: var(--space-7) var(--space-11);
    border-radius: var(--radius-control);
    background: var(--surface-card);
    font-size: var(--text-12);
  }

  .deps-distro {
    font-weight: var(--weight-semibold);
  }

  .deps-list {
    flex: 1 1 auto;
    min-height: 0;
    overflow-y: auto;
    display: flex;
    flex-direction: column;
    gap: var(--space-7);
  }

  .deps-empty {
    margin: var(--space-13) 0;
    text-align: center;
    color: var(--text-secondary);
    font-size: var(--text-13);
  }

  .deps-row {
    width: 100%;
    text-align: left;
    font: inherit;
    color: inherit;
    display: flex;
    align-items: flex-start;
    gap: var(--space-11);
    padding: var(--space-9) var(--space-11);
    border-radius: var(--radius-control);
    border: 1px solid var(--border-hairline);
    background: var(--surface-card);
    cursor: pointer;
  }

  .deps-row.selected {
    border-color: var(--color-accent);
  }

  .deps-row.disabled {
    cursor: default;
    opacity: 0.85;
  }

  .deps-check {
    width: var(--space-17);
    height: var(--space-17);
    border-radius: var(--radius-xs);
    border: 1.5px solid var(--border-strong);
    display: grid;
    place-items: center;
    font-size: var(--text-11);
    font-weight: var(--weight-bold);
    flex-shrink: 0;
    margin-top: var(--space-1);
  }

  .deps-check.radio {
    border-radius: var(--radius-full);
  }

  .deps-check.checked {
    background: var(--color-accent);
    border-color: var(--color-accent);
    color: var(--text-on-accent);
  }

  .deps-check.installed {
    background: var(--color-success);
    border-color: var(--color-success);
  }

  .deps-check.readonly:not(.checked) {
    border-style: dashed;
    opacity: 0.55;
  }

  .deps-info {
    flex: 1;
    min-width: 0;
  }

  .deps-row-top {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: var(--space-7);
  }

  .deps-tool {
    font-family: var(--font-mono);
    font-size: var(--text-13);
    font-weight: var(--weight-bold);
  }

  .deps-pkg {
    font-family: var(--font-mono);
    font-size: var(--text-11);
    color: var(--text-secondary);
  }

  .deps-spacer {
    flex: 1;
  }

  .deps-purpose {
    font-size: var(--text-12);
    color: var(--text-secondary);
    margin-top: var(--space-3);
  }

  .deps-note {
    font-size: var(--text-11);
    color: var(--color-warning);
    margin-top: var(--space-3);
  }

  .deps-note.danger {
    color: var(--color-danger);
  }

  .deps-inline-cmd {
    display: flex;
    align-items: center;
    gap: var(--space-7);
    margin-top: var(--space-5);
  }

  .deps-inline-cmd code {
    flex: 1;
    font-family: var(--font-mono);
    font-size: var(--text-11);
    padding: var(--space-3) var(--space-7);
    border-radius: var(--radius-xs);
    background: var(--surface-control);
    overflow-x: auto;
    white-space: nowrap;
  }

  .deps-pill {
    display: inline-flex;
    align-items: center;
    font-size: var(--text-11);
    font-weight: var(--weight-semibold);
    padding: var(--space-1) var(--space-7);
    border-radius: var(--radius-full);
    background: var(--surface-control);
    color: var(--text-secondary);
  }

  .deps-pill.mono {
    font-family: var(--font-mono);
  }

  .deps-pill.primary {
    background: var(--color-accent-soft);
    color: var(--color-accent-text);
  }

  .deps-pill.ok {
    background: var(--color-success-soft);
    color: var(--color-success);
  }

  .deps-pill.warn {
    background: var(--color-warning-soft);
    color: var(--color-warning);
  }

  .deps-pill.danger {
    background: var(--color-danger-soft);
    color: var(--color-danger);
  }

  .deps-cmd-box {
    border: 1px solid var(--border-hairline);
    border-radius: var(--radius-control);
    padding: var(--space-9) var(--space-11);
    background: var(--surface-card);
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
  }

  .deps-cmd-hdr {
    display: flex;
    align-items: center;
    justify-content: space-between;
    font-size: var(--text-12);
    font-weight: var(--weight-semibold);
    color: var(--text-secondary);
  }

  .deps-cmd-pre {
    margin: 0;
    font-family: var(--font-mono);
    font-size: var(--text-12);
    line-height: var(--leading-body);
    white-space: pre-wrap;
    word-break: break-all;
  }

  .deps-err {
    margin: 0;
    color: var(--color-danger);
    font-size: var(--text-12);
  }

  .deps-actions {
    display: flex;
    justify-content: flex-end;
    gap: var(--space-9);
  }
</style>
