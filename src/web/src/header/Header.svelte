<script lang="ts">
  import { untrack } from "svelte";
  import { rootId } from "../ids.ts";
  import { hasBlockedSession, sidebar } from "../sidebar/store.svelte.ts";
  import { app, small } from "../state.svelte.ts";
  import { showSidebar, view, workspace } from "../stream.ts";

  const connection = $derived(workspace.focused?.connection);
  const surfaceId = $derived(workspace.focused?.surface ?? null);
  const surface = $derived(surfaceId != null ? connection?.surfaces.get(surfaceId) ?? null : null);
  const surfaceList = $derived(
    connection ? [...connection.surfaces.values()].sort((a, b) => b.updated_ms - a.updated_ms) : [],
  );
  const openSurfaceIds = $derived(
    new Set(workspace.panesOf().filter((pane) => pane.connection === connection && pane.surface != null).map((pane) => pane.surface!)),
  );
  const agent = $derived(workspace.focused?.agent ?? "");
  const title = $derived(surfaceId != null ? (surface?.title || surfaceId) : (connection?.title(agent) ?? ""));
  const anyBlocked = $derived(hasBlockedSession(sidebar.live, sidebar.liveOverrides));
  let input = $state<HTMLInputElement>();
  let surfacesOpen = $state(false);
  let surfaceMenu = $state<HTMLDivElement>();

  $effect(() => {
    if (!surfacesOpen) return;
    if (surfaceList.length === 0) {
      surfacesOpen = false;
      return;
    }
    const onPointerDown = (event: PointerEvent) => {
      if (surfaceMenu && !surfaceMenu.contains(event.target as Node)) surfacesOpen = false;
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") surfacesOpen = false;
    };
    window.addEventListener("pointerdown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("pointerdown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  });

  $effect(() => {
    const cwd = connection?.agents.get(rootId(agent))?.cwd || connection?.session?.cwd || "";
    const label = title || cwd.replace(/\/+$/, "").split("/").pop() || cwd;
    document.title = label ? `${label} · jig` : "jig";
  });

  $effect(() => {
    if (!app.renaming || !input) return;
    input.value = untrack(() => title);
    input.focus();
    input.select();
  });

  function rename() {
    if (surfaceId == null && connection?.session && connection.known(agent)) app.renaming = true;
  }

  function pickSurface(id: string) {
    if (!connection) return;
    surfacesOpen = false;
    workspace.showSurface(connection.root || agent, id);
  }

  function splitSurface(id: string) {
    if (!connection) return;
    surfacesOpen = false;
    workspace.openSurface(connection.root || agent, id);
  }

  function keydown(event: KeyboardEvent) {
    if (event.key === "Escape") {
      event.preventDefault();
      app.renaming = false;
    } else if (event.key === "Enter" && !event.isComposing) {
      event.preventDefault();
      const next = input!.value.trim();
      app.renaming = false;
      connection?.request("set_title", { agent, title: next });
    }
  }
</script>

<header>
  {#if !sidebar.open}
    <button
      class="icon-button sidebar-toggle"
      class:blocked={anyBlocked}
      title={anyBlocked ? "Show sessions (waiting for input)" : "Show sessions"}
      aria-label="Show sessions"
      onclick={(event) => {
        event.stopPropagation();
        showSidebar(true);
      }}
    >
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="4" width="18" height="16" rx="2" /><path d="M9 4v16" /></svg>
      {#if anyBlocked}<span class="blocked-badge" aria-hidden="true"></span>{/if}
    </button>
  {/if}
  {#if connection && agent !== connection.root}
    <button class="crumb" title="Show the main agent" onclick={() => view(null)}>{connection.title(connection.root) || "Untitled"}</button>
  {/if}
  {#if app.renaming}
    <input class="title-input" bind:this={input} placeholder={agent === connection?.root ? "Session title (empty clears)" : "Agent title (empty clears)"} onkeydown={keydown} onblur={() => (app.renaming = false)} />
  {:else}
    <button
      class="title"
      class:untitled={!title}
      title={agent === connection?.root ? `Rename session ${connection.session?.id ?? ""}` : `Rename agent ${agent}`}
      onclick={rename}>{title || "Untitled"}</button
    >
  {/if}
  <span class="grow"></span>
  {#if surfaceList.length > 0}
    <div class="surface-picker" bind:this={surfaceMenu}>
      <button
        class="surface-pill"
        class:open={surfacesOpen}
        aria-haspopup="menu"
        aria-expanded={surfacesOpen}
        title={surfaceList.length === 1 ? `Show surface: ${surfaceList[0].title || surfaceList[0].id}` : `${surfaceList.length} surfaces in session`}
        onclick={() => (surfacesOpen = !surfacesOpen)}
      >
        Surfaces ({surfaceList.length})
      </button>
      {#if surfacesOpen}
        <div class="surface-menu" role="menu" aria-label="Session surfaces">
          {#each surfaceList as item (item.id)}
            {@const itemOpen = openSurfaceIds.has(item.id)}
            {@const itemCurrent = surfaceId === item.id}
            <div class="surface-row">
              <button
                class="surface-item"
                class:current={itemCurrent}
                role="menuitem"
                onclick={() => pickSurface(item.id)}
              >
                <span class="surface-item-head">
                  <span class="surface-item-title">{item.title || item.id}</span>
                  {#if itemCurrent}
                    <span class="surface-badge">current</span>
                  {:else if itemOpen}
                    <span class="surface-badge">open</span>
                  {/if}
                </span>
                <span class="surface-item-meta">{item.title && item.title !== item.id ? `${item.id} · ` : ""}v{item.version}</span>
              </button>
              {#if !itemOpen && !small.current}
                <button
                  class="icon-button surface-split"
                  title={`Open "${item.title || item.id}" in a split`}
                  aria-label={`Open ${item.title || item.id} in a split`}
                  onclick={() => splitSurface(item.id)}
                >
                  <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">
                    <rect x="3" y="4" width="18" height="16" rx="2" /><path d="M12 4v16" />
                  </svg>
                </button>
              {/if}
            </div>
          {/each}
        </div>
      {/if}
    </div>
  {/if}
  {#if workspace.focused}
    {#if !small.current}
      <button class="icon-button" title="Split right" aria-label="Split right" onclick={() => workspace.split("row")}>
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">
          <rect x="3" y="4" width="18" height="16" rx="2" /><path d="M12 4v16" />
        </svg>
      </button>
      <button class="icon-button" title="Split down" aria-label="Split down" onclick={() => workspace.split("column")}>
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">
          <rect x="3" y="4" width="18" height="16" rx="2" /><path d="M3 12h18" />
        </svg>
      </button>
    {/if}
    <button class="icon-button" title="New tab" aria-label="New tab" onclick={() => workspace.newTab()}>
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true">
        <rect x="3" y="4" width="18" height="16" rx="2" /><path d="M12 8.5v7M8.5 12h7" />
      </svg>
    </button>
  {/if}
  {#if connection?.session}
    <button
      class="icon-button"
      title="Session info"
      aria-label="Session info"
      onclick={() => (app.sessionInfoOpen = true)}
    >
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
        <circle cx="12" cy="12" r="9" />
        <path d="M12 11v5" />
        <circle cx="12" cy="8" r="0.6" fill="currentColor" />
      </svg>
    </button>
  {/if}
  <button class="icon-button" title="Commands (Ctrl+K)" aria-label="Commands" onclick={() => (app.paletteOpen = true)}>
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="m5 7 5 5-5 5M12 17h7" /></svg>
  </button>
  <button class="icon-button" title="Settings" aria-label="Settings" popovertarget="settings">
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="12" r="3" /><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z" /></svg>
  </button>
</header>

<style>
  header { display: flex; align-items: center; gap: 10px; padding: 8px 16px; font-size: var(--small); }
  header > * { white-space: nowrap; }
  .sidebar-toggle { position: relative; }
  .blocked-badge {
    position: absolute; top: 2px; right: 2px; width: 7px; height: 7px; border-radius: 50%;
    background: var(--warning-dot, var(--warning));
    box-shadow: 0 0 0 2px var(--bg);
    animation: pulse 1.2s ease-in-out infinite;
  }
  .grow { flex: 1; }
  .title {
    border: 1px solid transparent; font-weight: 600; padding: 2px 6px;
    overflow: hidden; text-overflow: ellipsis; min-width: 0; max-width: 40ch;
  }
  .title.untitled { color: var(--muted); font-weight: 400; }
  .title:hover { border-color: var(--line); background: transparent; }
  .title-input { min-width: 16em; }
  .crumb {
    border: 0; padding: 2px 0 2px 6px; color: var(--muted); background: transparent;
    overflow: hidden; text-overflow: ellipsis; min-width: 0; max-width: 24ch;
  }
  .crumb::after { content: " ›"; }
  .crumb:hover { color: var(--fg); }
  .surface-picker { position: relative; }
  .surface-pill {
    border: 1px solid var(--line);
    border-radius: 999px;
    padding: 2px 9px;
    font-size: var(--smaller);
    color: var(--accent);
    background: color-mix(in srgb, var(--accent) 10%, transparent);
  }
  .surface-pill:hover, .surface-pill.open { background: color-mix(in srgb, var(--accent) 18%, transparent); }
  .surface-menu {
    position: absolute;
    top: calc(100% + 6px);
    right: 0;
    z-index: 40;
    min-width: 240px;
    max-width: 340px;
    max-height: 60vh;
    overflow-y: auto;
    display: flex;
    flex-direction: column;
    gap: 2px;
    padding: 6px;
    background: var(--bg);
    color: var(--fg);
    border: 1px solid var(--line);
    border-radius: 10px;
    box-shadow: 0 8px 24px rgb(0 0 0 / 16%);
  }
  .surface-row { display: flex; align-items: center; gap: 4px; }
  .surface-item {
    flex: 1;
    min-width: 0;
    border: 0;
    border-radius: 7px;
    padding: 6px 8px;
    text-align: left;
    background: transparent;
    display: flex;
    flex-direction: column;
    gap: 2px;
  }
  .surface-item:hover { background: var(--soft); }
  .surface-item.current { background: color-mix(in srgb, var(--accent) 12%, transparent); }
  .surface-item-head { display: flex; align-items: center; gap: 6px; min-width: 0; }
  .surface-item-title {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font-weight: 500;
  }
  .surface-badge {
    font-size: 11px;
    color: var(--accent);
    border: 1px solid color-mix(in srgb, var(--accent) 30%, transparent);
    border-radius: 999px;
    padding: 0 6px;
    flex-shrink: 0;
  }
  .surface-item-meta {
    font-size: var(--smaller);
    color: var(--muted);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .surface-split { flex-shrink: 0; }
</style>
