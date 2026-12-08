<script lang="ts">
  /** A media control icon. */
  let { name }: { name: "play" | "pause" | "back" | "forward" } = $props();
</script>

<svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" fill="currentColor">
  {#if name === "play"}
    <path d="M4 2.5v11l9-5.5z" />
  {:else if name === "pause"}
    <rect x="3.5" y="2.5" width="3" height="11" rx="0.5" />
    <rect x="9.5" y="2.5" width="3" height="11" rx="0.5" />
  {:else if name === "back"}
    <rect x="2.5" y="2.5" width="2" height="11" rx="0.5" />
    <path d="M13 2.5v11L5.5 8z" />
  {:else}
    <path d="M3 2.5v11L10.5 8z" />
    <rect x="11.5" y="2.5" width="2" height="11" rx="0.5" />
  {/if}
</svg>

<style>
  svg {
    display: block;
  }
</style>
