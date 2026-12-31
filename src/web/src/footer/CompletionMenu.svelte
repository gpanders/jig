<script lang="ts">
  import type { AttachmentProvider } from "$protocol";
  import Icon from "../Icon.svelte";
  import { resolveIcon } from "../icons.ts";
  import { listen } from "../listen.ts";
  import { app } from "../state.svelte.ts";
  import type { CompletionSession } from "./completion.ts";

  const DISMISS_PX = 56;
  const FLICK_PX_PER_MS = 0.5;
  const START_PX = 6;

  let {
    id,
    session,
    provider,
    onSelect,
    onHover,
    onDismiss,
  }: {
    id: string;
    session: CompletionSession;
    provider?: AttachmentProvider;
    onSelect: (index: number) => void;
    onHover?: (index: number) => void;
    onDismiss?: () => void;
  } = $props();

  let listEl = $state<HTMLElement>();
  let dragY = $state(0);
  let dragging = $state(false);
  let touchStart: { x: number; y: number; time: number; head: boolean } | null = null;

  function resetDrag() {
    dragY = 0;
    dragging = false;
    touchStart = null;
  }

  function onTouchStart(event: TouchEvent) {
    if (!onDismiss || event.touches.length > 1) {
      resetDrag();
      return;
    }
    const touch = event.touches[0];
    const target = event.target as Element | null;
    if (target?.closest(".menu-close")) {
      resetDrag();
      return;
    }
    touchStart = {
      x: touch.clientX,
      y: touch.clientY,
      time: event.timeStamp,
      head: target?.closest(".menu-head") != null,
    };
  }

  function onTouchMove(event: TouchEvent) {
    if (!touchStart) return;
    if (event.touches.length !== 1) {
      resetDrag();
      return;
    }
    const { clientX, clientY } = event.touches[0];
    const y = clientY - touchStart.y;
    if (!dragging) {
      if (Math.abs(y) < START_PX) return;
      const atTop = !listEl || listEl.scrollTop <= 0;
      const allowed = y > 0 && (touchStart.head || atTop);
      if (!allowed || Math.abs(clientX - touchStart.x) > Math.abs(y)) {
        resetDrag();
        return;
      }
      dragging = true;
    }
    event.preventDefault();
    dragY = Math.max(0, y);
  }

  function onTouchEnd(event: TouchEvent) {
    if (dragging && touchStart) {
      const elapsed = Math.max(1, event.timeStamp - touchStart.time);
      const flicked = dragY > START_PX && dragY / elapsed > FLICK_PX_PER_MS;
      if (event.type === "touchend" && (dragY > DISMISS_PX || flicked)) {
        onDismiss?.();
      }
    }
    resetDrag();
  }

  const statusText = $derived(
    session.loading ? "loading…" : session.incomplete ? "more…" : "",
  );

  const providerTitle = $derived(provider?.description?.trim() || session.provider);
  const providerIcon = $derived(
    provider?.icon && resolveIcon(provider.icon, app.options.icons) ? provider.icon : null,
  );
  const hasDescriptions = $derived(
    session.filtered.some((idx) => Boolean(session.items[idx]?.description)),
  );

  $effect(() => {
    const idx = session.selected;
    if (!listEl || session.filtered.length === 0) return;
    const option = listEl.querySelector<HTMLElement>(`#${CSS.escape(`${id}-opt-${idx}`)}`);
    option?.scrollIntoView({ block: "nearest" });
  });
</script>

<div
  class="completion-menu"
  class:dragging
  role="presentation"
  style:transform={dragY > 0 ? `translateY(${dragY}px)` : undefined}
  style:opacity={dragY > 0 ? Math.max(0.65, 1 - dragY / 280) : undefined}
  {@attach listen("touchstart", onTouchStart)}
  {@attach listen("touchmove", onTouchMove)}
  {@attach listen("touchend", onTouchEnd)}
  {@attach listen("touchcancel", onTouchEnd)}
>
  <div class="menu-head">
    <div class="menu-head-left">
      {#if providerIcon}
        <Icon name={providerIcon} class="menu-icon" />
      {/if}
      <span class="menu-title">{providerTitle}</span>
      <span class="menu-prefix">{session.prefix}</span>
    </div>
    <div class="menu-head-right">
      <span class="menu-count">{session.filtered.length}{statusText ? ` · ${statusText}` : ""}</span>
      <span class="menu-hints" aria-hidden="true">
        <kbd>↑↓</kbd>
        <kbd>Tab</kbd>
        <kbd>Esc</kbd>
      </span>
      {#if onDismiss}
        <button
          type="button"
          class="menu-close"
          title="Close (Esc)"
          aria-label="Close completions"
          tabindex="-1"
          onmousedown={(event) => event.preventDefault()}
          onclick={() => onDismiss?.()}
        >
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true">
            <path d="m6 6 12 12M18 6 6 18" />
          </svg>
        </button>
      {/if}
    </div>
  </div>
  <div
    {id}
    class="menu-list"
    class:with-desc={hasDescriptions}
    role="listbox"
    aria-label="Prompt references"
    bind:this={listEl}
  >
    {#if session.filtered.length === 0}
      <div class="menu-empty">{session.loading ? "Loading…" : "No matches"}</div>
    {:else}
      {#each session.filtered as itemIndex, filteredIndex (itemIndex)}
        {@const item = session.items[itemIndex]}
        {@const selected = filteredIndex === session.selected}
        {@const hasIcon = Boolean(item.icon && resolveIcon(item.icon, app.options.icons))}
        <button
          type="button"
          class="menu-item"
          class:selected
          role="option"
          id={`${id}-opt-${filteredIndex}`}
          aria-selected={selected}
          tabindex="-1"
          onmousedown={(event) => event.preventDefault()}
          onmouseenter={() => onHover?.(filteredIndex)}
          onclick={() => onSelect(filteredIndex)}
        >
          <span class="item-lead">
            {#if hasIcon && item.icon}
              <Icon name={item.icon} class="item-icon" />
            {/if}
            <span class="item-label">{item.label || item.value}</span>
          </span>
          {#if hasDescriptions}
            <span class="item-desc">{item.description ?? ""}</span>
          {/if}
        </button>
      {/each}
    {/if}
  </div>
</div>

<style>
  .completion-menu {
    position: absolute;
    left: 0;
    right: 0;
    bottom: calc(100% - 1px);
    z-index: 30;
    container-type: inline-size;
    border: 1px solid var(--line);
    border-bottom: 0;
    border-radius: 14px 14px 0 0;
    background: var(--panel);
    overflow: hidden;
    transition: transform .18s ease-out, opacity .18s ease-out;
  }
  .completion-menu.dragging { transition: none; }
  :global([data-theme="warm"]) .completion-menu {
    border-radius: 10px 10px 0 0;
  }
  .menu-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 6px 12px;
    border-bottom: 1px solid var(--line);
    background: var(--soft);
    font-size: var(--tiny);
    color: var(--muted);
  }
  .menu-head-left {
    display: flex;
    align-items: center;
    gap: 7px;
    min-width: 0;
  }
  .menu-head-left :global(.menu-icon) {
    width: 14px;
    height: 14px;
    color: var(--accent);
    flex-shrink: 0;
  }
  .menu-title {
    font-weight: 600;
    color: var(--fg);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .menu-prefix {
    font-family: var(--mono);
    font-size: 0.92em;
    padding: 0 5px;
    border-radius: 4px;
    border: 1px solid var(--line);
    background: var(--bg);
    color: var(--muted);
    flex-shrink: 0;
  }
  .menu-head-right {
    display: flex;
    align-items: center;
    gap: 8px;
    flex-shrink: 0;
  }
  .menu-count { font-variant-numeric: tabular-nums; }
  .menu-hints {
    display: inline-flex;
    align-items: center;
    gap: 4px;
  }
  .menu-hints kbd {
    font-family: var(--mono);
    font-size: 0.9em;
    padding: 0 4px;
    border: 1px solid var(--line);
    border-radius: 4px;
    background: var(--bg);
    color: var(--muted);
  }
  .menu-close {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 22px;
    height: 22px;
    margin: -3px -4px -3px 0;
    padding: 0;
    border: 0;
    border-radius: 6px;
    background: transparent;
    color: var(--muted);
    cursor: pointer;
  }
  .menu-close:hover { background: var(--hover); color: var(--fg); }
  .menu-close svg { width: 13px; height: 13px; }
  .menu-list {
    max-height: min(270px, 40vh);
    overflow-x: hidden;
    overflow-y: auto;
    overscroll-behavior: contain;
    padding: 4px 6px;
    display: flex;
    flex-direction: column;
    gap: 1px;
  }
  .menu-list.with-desc {
    display: grid;
    grid-template-columns: minmax(0, max-content) minmax(0, 1fr);
    align-content: start;
    row-gap: 1px;
    column-gap: 14px;
  }
  .menu-empty {
    grid-column: 1 / -1;
    padding: 8px 10px;
    font-size: var(--smaller);
    color: var(--muted);
  }
  .menu-item {
    display: flex;
    align-items: center;
    gap: 8px;
    width: 100%;
    text-align: left;
    border: 0;
    border-radius: 6px;
    padding: 6px 10px;
    font-size: var(--smaller);
    line-height: 1.35;
    background: transparent;
    color: var(--fg);
  }
  .menu-list.with-desc .menu-item {
    display: grid;
    grid-column: 1 / -1;
    grid-template-columns: subgrid;
    align-items: baseline;
    gap: normal;
  }
  .menu-item:hover { background: var(--hover); }
  .menu-item.selected {
    background: color-mix(in srgb, var(--accent) 13%, transparent);
    box-shadow: inset 2px 0 0 var(--accent);
    color: var(--fg);
  }
  .item-lead {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    min-width: 0;
  }
  .menu-list.with-desc .item-lead {
    max-width: min(24rem, 50cqi);
  }
  .menu-item :global(.item-icon) {
    width: 14px;
    height: 14px;
    color: var(--muted);
    flex-shrink: 0;
  }
  .item-label {
    font-family: var(--mono);
    font-size: 0.94em;
    font-weight: 500;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .item-desc {
    color: var(--muted);
    font-size: var(--smaller);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    min-width: 0;
  }
  .menu-item.selected .item-desc {
    color: var(--fg);
    opacity: 0.88;
  }
  @media (pointer: coarse), (max-width: 600px) {
    .menu-hints { display: none; }
  }
  @media (pointer: coarse) {
    .menu-head { touch-action: none; }
    .menu-close { width: 32px; height: 32px; margin: -6px -6px -6px 0; }
    .menu-close svg { width: 15px; height: 15px; }
    .menu-item { padding: 10px 12px; font-size: var(--small); }
  }
  @media (hover: none) and (pointer: coarse) {
    .menu-close:hover { background: transparent; color: var(--muted); }
    .menu-close:active { background: var(--hover); color: var(--fg); }
    .menu-item:hover,
    .menu-item.selected {
      background: transparent;
      box-shadow: none;
    }
    .menu-item:active { background: var(--hover); }
    .menu-item.selected .item-desc { color: var(--muted); opacity: 1; }
  }
  @media (prefers-reduced-motion: reduce) {
    .completion-menu { transition: none; }
  }
</style>
