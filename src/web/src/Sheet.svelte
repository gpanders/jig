<script lang="ts">
  import type { Snippet } from "svelte";

  let { open, label, close, children }: {
    open: boolean;
    label: string;
    close: () => void;
    children: Snippet;
  } = $props();

  const DISMISS_PX = 80;

  let dialog: HTMLDialogElement;
  let offset = $state(0);
  let dragged = false;

  $effect(() => {
    if (open && !dialog.open) {
      offset = 0;
      dialog.showModal();
      dialog.focus();
    } else if (!open && dialog.open) {
      dialog.close();
    }
  });

  function drag(event: PointerEvent) {
    const handle = event.currentTarget as HTMLElement;
    const start = event.clientY;
    dragged = false;
    handle.setPointerCapture(event.pointerId);
    handle.onpointermove = (move) => {
      offset = Math.max(0, move.clientY - start);
      if (offset > 5) dragged = true;
    };
    handle.onpointerup = handle.onpointercancel = () => {
      handle.onpointermove = handle.onpointerup = handle.onpointercancel = null;
      if (offset > DISMISS_PX) close();
      else offset = 0;
    };
  }
</script>

<!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_noninteractive_element_interactions -->
<dialog
  class="sheet"
  tabindex="-1"
  aria-label={label}
  bind:this={dialog}
  style:transform={offset > 0 ? `translateY(${offset}px)` : undefined}
  onclose={() => !dialog.open && open && close()}
  onclick={(event) => event.target === dialog && close()}
>
  <div class="body">
    <button type="button" class="handle" aria-label="Close" onpointerdown={drag} onclick={() => !dragged && close()}></button>
    {@render children()}
  </div>
</dialog>

<style>
  dialog {
    position: fixed; inset: auto 0 0; margin: 0; padding: 0; border: 0;
    width: 100%; max-width: none; max-height: 85dvh; overflow-y: auto; overscroll-behavior: contain;
    background: var(--bg); color: var(--fg); border-radius: 20px 20px 0 0;
    font-size: var(--font); white-space: normal;
  }
  dialog[open] { animation: rise .25s cubic-bezier(.2, .8, .2, 1); }
  dialog:focus { outline: 0; }
  dialog::backdrop { background: rgb(0 0 0 / 35%); }
  .body { padding: 0 16px calc(16px + env(safe-area-inset-bottom)); }
  .handle {
    position: sticky; top: 0; z-index: 1; display: block; width: 100%; height: 28px; padding: 0;
    border: 0; border-radius: 0; background: var(--bg); touch-action: none;
  }
  .handle::after {
    content: ""; display: block; width: 36px; height: 5px; margin: 0 auto; border-radius: 3px; background: var(--faint);
  }
  dialog :global(.sheet-title) { margin: 0 0 8px; font-size: 1.125rem; font-weight: 600; overflow-wrap: anywhere; }
  dialog :global(.sheet-item) {
    display: flex; align-items: center; gap: 12px; width: 100%; min-height: 48px; padding: 8px 4px; text-align: left;
    border: 0; border-bottom: 1px solid var(--line); border-radius: 0; background: transparent; color: inherit; text-decoration: none;
  }
  dialog :global(.sheet-item:last-child) { border-bottom: 0; }
  dialog :global(.sheet-item.danger) { color: var(--error); }
  @keyframes rise { from { transform: translateY(100%); } }
  @media (prefers-reduced-motion: reduce) {
    dialog[open] { animation: none; }
  }
</style>
