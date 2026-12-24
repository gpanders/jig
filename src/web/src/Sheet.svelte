<script lang="ts">
  import type { Snippet } from "svelte";

  let { open, tall = false, label, close, children }: {
    open: boolean;
    tall?: boolean;
    label: string;
    close: () => void;
    children: Snippet;
  } = $props();

  const DISMISS_PX = 80;
  const FLICK_PX_PER_MS = 0.5;
  const START_PX = 6;

  let dialog: HTMLDialogElement;
  let offset = $state(0);
  let dragging = $state(false);
  let below = $state(0);
  let visible = $state<number | null>(null);
  let start: { x: number; y: number; time: number; handle: boolean } | null = null;

  $effect(() => {
    if (open && !dialog.open) {
      offset = 0;
      dialog.showModal();
      dialog.focus();
    } else if (!open && dialog.open) {
      dialog.close();
    }
  });

  $effect(() => {
    const viewport = window.visualViewport;
    if (!open || !viewport) return;
    const measure = () => {
      visible = viewport.height;
      below = Math.max(0, document.documentElement.clientHeight - viewport.height - viewport.offsetTop);
    };
    measure();
    viewport.addEventListener("resize", measure);
    viewport.addEventListener("scroll", measure);
    return () => {
      viewport.removeEventListener("resize", measure);
      viewport.removeEventListener("scroll", measure);
    };
  });

  $effect(() => {
    // Svelte adds touch listeners as passive, which cannot stop the scroll.
    dialog.addEventListener("touchmove", move, { passive: false });
    return () => dialog.removeEventListener("touchmove", move);
  });

  function touchstart(event: TouchEvent) {
    const touch = event.touches[0];
    const target = event.target as Element;
    start = event.touches.length > 1
      ? null
      : { x: touch.clientX, y: touch.clientY, time: event.timeStamp, handle: target.closest(".handle") != null };
  }

  function move(event: TouchEvent) {
    if (!start) return;
    const { clientX, clientY } = event.touches[0];
    const y = clientY - start.y;
    if (!dragging) {
      if (Math.abs(y) < START_PX) return;
      const scrolls = dialog.scrollHeight > dialog.clientHeight;
      const allowed = start.handle || !scrolls || (y > 0 && dialog.scrollTop <= 0);
      if (!allowed || Math.abs(clientX - start.x) > Math.abs(y)) {
        start = null;
        return;
      }
      dragging = true;
    }
    event.preventDefault();
    offset = y > 0 ? y : -4 * Math.sqrt(-y);
  }

  function touchend(event: TouchEvent) {
    if (dragging && start) {
      const flicked = offset > START_PX && offset / (event.timeStamp - start.time) > FLICK_PX_PER_MS;
      if (event.type === "touchend" && (offset > DISMISS_PX || flicked)) close();
      else offset = 0;
    }
    dragging = false;
    start = null;
  }
</script>

<!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_noninteractive_element_interactions -->
<dialog
  class="sheet"
  tabindex="-1"
  aria-label={label}
  bind:this={dialog}
  class:dragging
  class:tall
  style:bottom={`${below}px`}
  style:--visible={visible === null ? undefined : `${visible}px`}
  style:transform={offset === 0 ? undefined : `translateY(${offset}px)`}
  ontouchstart={touchstart}
  ontouchend={touchend}
  ontouchcancel={touchend}
  onclose={() => !dialog.open && open && close()}
  onclick={(event) => event.target === dialog && close()}
>
  <div class="body">
    <button type="button" class="handle" aria-label="Close" onclick={close}></button>
    {@render children()}
  </div>
</dialog>

<style>
  dialog {
    position: fixed; inset: auto 0 0; margin: 0; padding: 0; border: 0;
    width: 100%; max-width: none; max-height: calc(var(--visible, 100dvh) * .85); overflow-y: auto; overscroll-behavior: contain;
    background: var(--bg); color: var(--fg); border-radius: 20px 20px 0 0;
    font-size: var(--font); white-space: normal; box-shadow: 0 80px 0 var(--bg); transition: transform .2s ease-out;
  }
  dialog.tall { height: calc(var(--visible, 100dvh) * .94); max-height: none; }
  dialog.dragging { transition: none; }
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
    dialog { transition: none; }
  }
</style>
