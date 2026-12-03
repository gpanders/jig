<script lang="ts">
  import Dialog from "./Dialog.svelte";
  import { dialogs } from "./store.svelte.ts";
</script>

{#each dialogs as dialog (dialog.id)}
  <Dialog {dialog} />
{/each}
