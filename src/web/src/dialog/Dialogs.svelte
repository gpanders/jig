<script lang="ts">
  import { usePane } from "../context.ts";
  import Dialog from "./Dialog.svelte";

  const pane = usePane();
</script>

{#each pane.connection.dialogs as dialog (dialog.id)}
  <Dialog {dialog} />
{/each}
