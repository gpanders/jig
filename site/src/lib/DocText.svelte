<script lang="ts">
  /** Text from a doc comment, with each `quoted` span shown as code. */
  let { text }: { text: string } = $props();
</script>

{#each text.split("`") as part, index}
  {#if index % 2}<code>{part}</code>{:else}{part}{/if}
{/each}
