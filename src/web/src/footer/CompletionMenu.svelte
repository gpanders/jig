<script lang="ts">
  import type { AttachmentProvider } from "$protocol";
  import Icon from "../Icon.svelte";
  import { resolveIcon } from "../icons.ts";
  import { app } from "../state.svelte.ts";
  import type { CompletionSession } from "./completion.ts";

  let {
    id,
    session,
    provider,
    onSelect,
    onHover,
  }: {
    id: string;
    session: CompletionSession;
    provider?: AttachmentProvider;
    onSelect: (index: number) => void;
    onHover?: (index: number) => void;
  } = $props();

  let listEl = $state<HTMLElement>();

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

<div class="completion-menu" role="presentation">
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
  }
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
  .menu-list {
    max-height: min(270px, 40vh);
    overflow-x: hidden;
    overflow-y: auto;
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
    .menu-item { padding: 10px 12px; font-size: var(--small); }
  }
</style>
