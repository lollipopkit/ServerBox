<script lang="ts">
  /// The icons of a desk, as the desk shows them.

  import DeskIcons from '../../desk/shell/DeskIcons.svelte'
  import { provideDesk, type Desk } from '../../desk/deskState.svelte'

  interface Props {
    desk: Desk
  }

  const props: Props = $props()
  // svelte-ignore state_referenced_locally
  provideDesk(props.desk)
</script>

<DeskIcons />
