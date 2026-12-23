<script lang="ts">
  import { prefersReducedMotion } from "svelte/motion";
  import { fade } from "svelte/transition";
  import { toast } from "./toast.svelte.ts";

  const FADE_MS = 150;
</script>

<div class="anchor" role="status">
  {#if toast.current}<div class="toast {toast.current.kind}" transition:fade={{ duration: prefersReducedMotion.current ? 0 : FADE_MS }}>{toast.current.text}</div>{/if}
</div>

<style>
  .anchor { position: relative; }
  .toast {
    position: absolute;
    left: 50%;
    transform: translateX(-50%);
    bottom: 44px;
    z-index: 3;
    width: max-content;
    max-width: calc(100% - 24px);
    border: 1px solid var(--line);
    border-radius: 14px;
    background: var(--bg);
    color: var(--fg);
    font-size: var(--smaller);
    padding: 3px 12px;
    box-shadow: 0 2px 8px rgb(0 0 0 / 10%);
    overflow-wrap: anywhere;
    pointer-events: none;
  }
  .toast.err { color: var(--error); }
  .toast.warning { color: var(--warning); }
</style>
