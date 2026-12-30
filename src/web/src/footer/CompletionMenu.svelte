<script lang="ts">
  import Icon from "../Icon.svelte";
  import { resolveIcon } from "../icons.ts";
  import { app } from "../state.svelte.ts";
  import type { CompletionSession } from "./completion.ts";

  let {
    id,
    session,
    onSelect,
    onHover,
  }: {
    id: string;
    session: CompletionSession;
    onSelect: (index: number) => void;
    onHover?: (index: number) => void;
  } = $props();

  let listEl = $state<HTMLElement>();

  const statusText = $derived(
    session.loading ? "loading…" : session.incomplete ? "more…" : "",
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
    <span class="menu-title">{session.prefix}{session.provider}</span>
    <span class="menu-count">{session.filtered.length}{statusText ? ` · ${statusText}` : ""}</span>
  </div>
  <div
    {id}
    class="menu-list"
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
          {#if hasIcon && item.icon}
            <Icon name={item.icon} class="item-icon" />
          {/if}
          <span class="item-label">{item.label || item.value}</span>
          {#if item.description}
            <span class="item-desc">{item.description}</span>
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
    bottom: calc(100% + 6px);
    z-index: 30;
    max-width: min(100%, 42rem);
    border: 1px solid var(--line);
    border-radius: 10px;
    background: var(--bg);
    box-shadow: 0 8px 24px color-mix(in srgb, var(--fg) 12%, transparent);
    overflow: hidden;
  }
  .menu-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 4px 10px;
    border-bottom: 1px solid var(--line);
    background: var(--panel);
    font-size: var(--tiny);
    color: var(--muted);
  }
  .menu-title { font-weight: 600; color: var(--fg); }
  .menu-list {
    max-height: min(260px, 40vh);
    overflow-y: auto;
    padding: 4px;
    display: flex;
    flex-direction: column;
    gap: 1px;
  }
  .menu-empty {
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
  .menu-item:hover { background: var(--hover); }
  .menu-item.selected {
    background: color-mix(in srgb, var(--accent) 16%, transparent);
    color: var(--fg);
  }
  .menu-item :global(.item-icon) {
    width: 14px;
    height: 14px;
    color: var(--muted);
    flex-shrink: 0;
  }
  .item-label {
    font-weight: 500;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .item-desc {
    margin-left: auto;
    color: var(--muted);
    font-size: var(--tiny);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    max-width: 50%;
  }
  @media (pointer: coarse) {
    .menu-item { padding: 10px 12px; font-size: var(--small); }
  }
</style>
