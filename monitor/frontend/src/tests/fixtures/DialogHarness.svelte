<script lang="ts">
  import Dialog from '../../desk/lk/Dialog.svelte'

  const {
    onclose = () => {},
    oninnerclose = () => {},
    autofocusSecond = false,
    showHandoff = false,
  }: {
    onclose?: () => void
    oninnerclose?: () => void
    autofocusSecond?: boolean
    showHandoff?: boolean
  } = $props()

  let open = $state(false)
  let inner = $state(false)
  let successor = $state(false)
  let priorSuccessor = $state(false)
</script>

<button type="button" onclick={() => (open = true)}>Open</button>
<button type="button">Behind</button>
<Dialog
  open={priorSuccessor}
  title="Prior successor dialog"
  onclose={() => {
    priorSuccessor = false
  }}
>
  <input aria-label="Prior successor field" />
</Dialog>
<Dialog
  {open}
  wide
  title="Dialog"
  onclose={() => {
    onclose()
    open = false
  }}
>
  <input aria-label="First" />
  <input aria-label="Second" data-autofocus={autofocusSecond || undefined} />
  <button type="button" onclick={() => (inner = true)}>Inner</button>
  {#if showHandoff}
    <button
      type="button"
      onclick={() => {
        open = false
        successor = true
      }}
    >
      Handoff
    </button>
    <button
      type="button"
      onclick={() => {
        priorSuccessor = true
        open = false
      }}
    >
      Handoff prior
    </button>
    <button type="button" onclick={() => (priorSuccessor = true)}>Open prior</button>
    <button type="button" onclick={() => (open = false)}>Close outer</button>
  {/if}
  <Dialog
    open={inner}
    title="Inner dialog"
    onclose={() => {
      oninnerclose()
      inner = false
    }}
  >
    <input aria-label="Inner field" />
  </Dialog>
</Dialog>
<Dialog
  open={successor}
  title="Successor dialog"
  onclose={() => {
    successor = false
  }}
>
  <input aria-label="Successor field" />
</Dialog>
