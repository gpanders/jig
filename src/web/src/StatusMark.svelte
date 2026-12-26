<script lang="ts">
  export type MarkState = "pending" | "background" | "running" | "done" | "failed";

  let { state }: { state: MarkState } = $props();
</script>

<span class="mark {state}" aria-hidden="true">
  {#if state === "pending"}
    <svg viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.9" fill="none" stroke="currentColor" stroke-width="1.2" /></svg>
  {:else if state === "background" || state === "running"}
    <span class="ring">
      <svg viewBox="-.5 -.5 13 13" fill="none" stroke="currentColor"><circle cx="6" cy="6" r="5" opacity=".25" /></svg>
      <span class="half right"><svg viewBox="-.5 -.5 13 13" fill="none" stroke="currentColor"><path d="M6 1A5 5 0 0 1 6 11" /></svg></span>
      <span class="half left"><svg viewBox="-.5 -.5 13 13" fill="none" stroke="currentColor"><path d="M6 1A5 5 0 0 1 6 11" /></svg></span>
    </span>
  {:else if state === "done"}
    <svg viewBox="0 0 12 12"><path d="M1.8 6.4L4.5 9.2L10.2 2.8" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" /></svg>
  {:else}
    <svg viewBox="0 0 12 12"><path d="M2.6 2.6L9.4 9.4M9.4 2.6L2.6 9.4" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" /></svg>
  {/if}
</span>

<style>
  /* An even width puts the seam between the halves on a whole pixel. */
  .ring { position: relative; display: block; width: var(--ring-size, 14px); height: var(--ring-size, 14px); }
  .ring svg { width: var(--ring-size, 14px); height: var(--ring-size, 14px); stroke-width: var(--ring-stroke, 1.7); }
  .half { position: absolute; top: 0; width: 50%; height: 100%; overflow: hidden; }
  .right { right: 0; }
  .left { left: 0; }
  .half svg { position: absolute; top: 0; }
  .right svg { right: 0; animation: ring-right 2s infinite; }
  .left svg { left: 0; animation: ring-left 2s infinite; }
  /* The two curves are the halves of ease-in-out, so the ring turns as one. */
  @keyframes ring-right {
    0% { transform: rotate(-180deg); animation-timing-function: cubic-bezier(.42, 0, .71, .5); }
    25% { transform: rotate(0deg); }
    50% { transform: rotate(0deg); animation-timing-function: cubic-bezier(.42, 0, .71, .5); }
    75%, 100% { transform: rotate(180deg); }
  }
  @keyframes ring-left {
    0% { transform: rotate(0deg); }
    25% { transform: rotate(0deg); animation-timing-function: cubic-bezier(.29, .5, .58, 1); }
    50% { transform: rotate(180deg); }
    75% { transform: rotate(180deg); animation-timing-function: cubic-bezier(.29, .5, .58, 1); }
    100% { transform: rotate(360deg); }
  }
  @media (prefers-reduced-motion: reduce) {
    .half svg { animation: none; }
    .left svg { transform: rotate(90deg); }
  }
</style>
