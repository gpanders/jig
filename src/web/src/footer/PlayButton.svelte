<script lang="ts">
  import { showToast } from "../toast.svelte.ts";

  let { url }: { url: string } = $props();
  let player: HTMLAudioElement;
  let paused = $state(true);
  const label = $derived(paused ? "Play recording" : "Pause recording");

  function toggle() {
    if (paused) player.play().catch(() => showToast("err", "Cannot play the recording"));
    else player.pause();
  }
</script>

<audio src={url} bind:this={player} bind:paused></audio>
<button type="button" title={label} aria-label={label} onclick={toggle}>
  <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d={paused ? "M8 5v14l11-7z" : "M7 5h4v14H7zM13 5h4v14h-4z"} /></svg>
</button>

<style>
  button {
    width: 32px; height: 32px; padding: 0; border: 0; border-radius: 50%; flex-shrink: 0;
    display: flex; align-items: center; justify-content: center; background: var(--hover); color: var(--fg);
  }
  svg { width: 16px; height: 16px; }
  @media (pointer: coarse) {
    button { width: 40px; height: 40px; }
  }
</style>
