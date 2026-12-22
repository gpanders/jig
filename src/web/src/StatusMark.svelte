<script lang="ts">
  export type MarkState = "pending" | "background" | "running" | "done" | "failed";

  let { state }: { state: MarkState } = $props();
</script>

<span class="mark {state}" aria-hidden="true">
  {#if state === "pending"}
    <svg viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.9" fill="none" stroke="currentColor" stroke-width="1.2" /></svg>
  {:else if state === "background"}
    <svg viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.9" fill="none" stroke="currentColor" stroke-width="1.2" /><circle cx="6" cy="6" r="2.2" fill="currentColor" /></svg>
  {:else if state === "running"}
    <svg viewBox="0 0 12 12"><circle cx="6" cy="6" r="5.5" fill="currentColor" /></svg>
  {:else if state === "done"}
    <svg viewBox="0 0 12 12"><path d="M1.8 6.4L4.5 9.2L10.2 2.8" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" /></svg>
  {:else}
    <svg viewBox="0 0 12 12"><path d="M2.6 2.6L9.4 9.4M9.4 2.6L2.6 9.4" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" /></svg>
  {/if}
</span>
