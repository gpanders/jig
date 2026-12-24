<script lang="ts">
  export type MarkState = "pending" | "background" | "running" | "done" | "failed";

  let { state }: { state: MarkState } = $props();
</script>

<span class="mark {state}" aria-hidden="true">
  {#if state === "pending"}
    <svg viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.9" fill="none" stroke="currentColor" stroke-width="1.2" /></svg>
  {:else if state === "background" || state === "running"}
    <svg viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.7">
      <circle cx="6" cy="6" r="5" opacity=".25" />
      <circle class="elapsed" cx="6" cy="6" r="5" pathLength="100" stroke-dasharray="100" transform="rotate(-90 6 6)" />
    </svg>
  {:else if state === "done"}
    <svg viewBox="0 0 12 12"><path d="M1.8 6.4L4.5 9.2L10.2 2.8" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" /></svg>
  {:else}
    <svg viewBox="0 0 12 12"><path d="M2.6 2.6L9.4 9.4M9.4 2.6L2.6 9.4" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" /></svg>
  {/if}
</span>

<style>
  .elapsed {
    stroke-dashoffset: 100;
    animation: ring-fill 2s infinite;
  }
  @keyframes ring-fill {
    0% { stroke-dashoffset: 100; animation-timing-function: ease-in-out; }
    50% { stroke-dashoffset: 0; animation-timing-function: ease-in-out; }
    100% { stroke-dashoffset: -100; }
  }
  @media (prefers-reduced-motion: reduce) {
    .elapsed {
      animation: none;
      stroke-dashoffset: 25;
    }
  }
</style>
