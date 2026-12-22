<script lang="ts">
  export type MarkState = "pending" | "background" | "running" | "done" | "failed";

  let { state }: { state: MarkState } = $props();
</script>

<span class="mark {state}" aria-hidden="true">
  {#if state === "pending"}
    <svg viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.85" fill="none" stroke="currentColor" stroke-width="1.3" /></svg>
  {:else if state === "background"}
    <svg viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.85" fill="none" stroke="currentColor" stroke-width="1.3" /><circle cx="6" cy="6" r="2.4" fill="currentColor" /></svg>
  {:else if state === "running"}
    <svg viewBox="0 0 12 12"><circle cx="6" cy="6" r="5.5" fill="currentColor" /></svg>
  {:else if state === "done"}
    ✓
  {:else}
    ✗
  {/if}
</span>
