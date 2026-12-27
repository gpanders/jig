<script lang="ts">
  import { tick, untrack } from "svelte";
  import type { Surface } from "$protocol";
  import { drag } from "../drag.svelte.ts";
  import { rootId } from "../ids.ts";
  import { listen } from "../listen.ts";
  import { jobsRunning } from "../live.ts";
  import { hasBlockedSession, sidebar } from "../sidebar/store.svelte.ts";
  import { backToAgent } from "../screens.ts";
  import JobRows from "../footer/JobRows.svelte";
  import Sheet from "../Sheet.svelte";
  import StatusMark from "../StatusMark.svelte";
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
  const child = $derived(connection != null && agent !== connection.root);
  const cwd = $derived(connection?.agents.get(rootId(agent))?.cwd || connection?.session?.cwd || "");
  const preview = $derived(sidebar.list.find((entry) => entry.id === rootId(agent))?.preview);
  const jobs = $derived(connection?.runningJobs(agent) ?? []);
  let input = $state<HTMLInputElement>();
  let jobsOpen = $state(false);
  let nameButton = $state<HTMLButtonElement>();
  let surfacesOpen = $state(false);
  let confirmingSurface = $state<string | null>(null);
  let moreOpen = $state(false);
  let surfaceMenu = $state<HTMLDivElement>();
  let moreMenu = $state<HTMLDivElement>();

  $effect(() => {
    if (jobs.length > 0 || !jobsOpen) return;
    jobsOpen = false;
    void tick().then(() => nameButton?.focus());
  });

  $effect(() => {
    if (!surfacesOpen) confirmingSurface = null;
  });

  $effect(() => {
    if (confirmingSurface != null && !surfaceList.some((item) => item.id === confirmingSurface)) {
      confirmingSurface = null;
    }
  });

  $effect(() => {
    if (!small.current) moreOpen = false;
  });

  $effect(() => {
    if (!surfacesOpen && !moreOpen) return;
    if (surfacesOpen && surfaceList.length === 0) {
      surfacesOpen = false;
      if (!moreOpen) return;
    }
    const onPointerDown = (event: PointerEvent) => {
      const target = event.target as Node;
      if (surfacesOpen && surfaceMenu && !surfaceMenu.contains(target)) surfacesOpen = false;
      if (moreOpen && moreMenu && !moreMenu.contains(target)) moreOpen = false;
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        if (confirmingSurface != null) {
          cancelRemoveSurface(confirmingSurface);
          return;
        }
        surfacesOpen = false;
        moreOpen = false;
      }
    };
    window.addEventListener("pointerdown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("pointerdown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  });

  $effect(() => {
    const label = title || folder(cwd);
    document.title = label ? `${label} · jig` : "jig";
  });

  $effect(() => {
    if (!app.renaming || !input) return;
    input.value = untrack(() => title);
    input.focus();
    input.select();
  });

  function folder(path: string) {
    return path.replace(/\/+$/, "").split("/").pop() || path;
  }

  function back() {
    if (!child) showSidebar(true);
    else if (!backToAgent()) view(null);
  }

  function rename() {
    if (surfaceId == null && connection?.session && connection.known(agent)) app.renaming = true;
  }

  function toggleSurfaces() {
    moreOpen = false;
    surfacesOpen = !surfacesOpen;
  }

  function toggleMore() {
    surfacesOpen = false;
    moreOpen = !moreOpen;
  }

  function pickSurface(id: string) {
    if (!connection) return;
    surfacesOpen = false;
    workspace.showSurface(connection.root || agent, id);
  }

  function dragSurface(event: PointerEvent, { id, title }: Surface) {
    if (!connection) return;
    const source = { session: connection.root || agent, surface: id };
    drag.press(event, { source, label: title || id }, () => (surfacesOpen = false));
  }

  function splitSurface(id: string) {
    if (!connection) return;
    surfacesOpen = false;
    workspace.openSurface(connection.root || agent, id);
  }

  async function askRemoveSurface(id: string) {
    confirmingSurface = id;
    await tick();
    surfaceMenu?.querySelector<HTMLButtonElement>(".surface-confirm .confirm-no")?.focus();
  }

  async function cancelRemoveSurface(id: string) {
    confirmingSurface = null;
    await tick();
    const buttons = surfaceMenu?.querySelectorAll<HTMLButtonElement>(".surface-delete") ?? [];
    for (const button of buttons) {
      if (button.dataset.surface === id) {
        button.focus();
        return;
      }
    }
  }

  function removeSurface(id: string) {
    confirmingSurface = null;
    connection?.request("surface_remove", id);
  }

  function keydown(event: KeyboardEvent) {
    if (event.key === "Escape") {
      event.preventDefault();
      app.renaming = false;
    } else if (event.key === "Enter" && !event.isComposing) {
      event.preventDefault();
      const next = input!.value.trim();
      app.renaming = false;
      connection?.request("agent_update", { agent, title: next });
    }
  }
</script>

{#snippet surfaceItems()}
  {#each surfaceList as item (item.id)}
    {@const itemOpen = openSurfaceIds.has(item.id)}
    {@const itemCurrent = surfaceId === item.id}
    {#if confirmingSurface === item.id}
      <div class="surface-confirm">
        <span class="confirm-text">Delete "{item.title || item.id}"?</span>
        <button
          type="button"
          class="confirm-yes"
          onclick={() => removeSurface(item.id)}
        >Delete</button>
        <button
          type="button"
          class="confirm-no"
          onclick={() => cancelRemoveSurface(item.id)}
        >Cancel</button>
      </div>
    {:else}
      <div class="surface-row">
        <button
          class="surface-item"
          class:current={itemCurrent}
          onclick={() => pickSurface(item.id)}
          {@attach !small.current && listen("pointerdown", (event) => dragSurface(event, item))}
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
        <button
          class="icon-button surface-delete"
          data-surface={item.id}
          title={`Delete surface "${item.title || item.id}"`}
          aria-label={`Delete surface ${item.title || item.id}`}
          onclick={() => askRemoveSurface(item.id)}
        >
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <path d="M4 7h16M9 7V5a1 1 0 0 1 1-1h4a1 1 0 0 1 1 1v2M6 7l1 13a1 1 0 0 0 1 1h8a1 1 0 0 0 1-1l1-13" />
          </svg>
        </button>
      </div>
    {/if}
  {/each}
{/snippet}

<header>
  {#if small.current}
    <button
      class="icon-button back"
      aria-label={child ? "Show the main agent" : "Back to sessions"}
      onclick={back}
    >
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
        <path d="m15 5-7 7 7 7" />
      </svg>
      {#if anyBlocked && !connection?.dialogs.length}<span class="blocked-badge" aria-hidden="true"></span>{/if}
    </button>
  {:else if !sidebar.open}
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
  {#if child && connection && !small.current}
    <button class="crumb" title="Show the main agent" onclick={() => view(null)}>{connection.title(connection.root) || "Untitled"}</button>
  {/if}
  {#if app.renaming}
    <input class="title-input" bind:this={input} placeholder={agent === connection?.root ? "Session title (empty clears)" : "Agent title (empty clears)"} onkeydown={keydown} onblur={() => (app.renaming = false)} />
  {:else if small.current}
    <div class="title">
      <button class="name" bind:this={nameButton} disabled={!connection?.session} onclick={() => (app.sessionInfoOpen = true)}>
        <span>{title || preview || "Untitled"}</span>
      </button>
      {#if jobs.length > 0}
        <button class="subtitle jobs-line" aria-haspopup="dialog" aria-expanded={jobsOpen} onclick={() => (jobsOpen = true)}>
          <StatusMark state="background" />
          <span>{jobsRunning(jobs.length)}</span>
        </button>
      {:else}
        <span class="subtitle">{folder(cwd)}</span>
      {/if}
    </div>
    {#if workspace.focused}
      <Sheet open={jobsOpen} label="Jobs" close={() => (jobsOpen = false)}>
        <h2 class="sheet-title">Jobs</h2>
        {#if jobsOpen}<JobRows pane={workspace.focused} {jobs} opened={() => (jobsOpen = false)} />{/if}
      </Sheet>
    {/if}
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
        aria-expanded={surfacesOpen}
        aria-label={`Surfaces (${surfaceList.length})`}
        title={surfaceList.length === 1 ? `Show surface: ${surfaceList[0].title || surfaceList[0].id}` : `${surfaceList.length} surfaces in session`}
        onclick={toggleSurfaces}
      >
        {#if small.current}
          <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round" aria-hidden="true">
            <path d="m10 3 7 4-7 4-7-4 7-4Z" /><path d="m3 10 7 4 7-4" /><path d="m3 13.5 7 4 7-4" />
          </svg>
          <span>{surfaceList.length}</span>
        {:else}
          Surfaces ({surfaceList.length})
        {/if}
      </button>
      {#if small.current}
        <Sheet open={surfacesOpen} label="Session surfaces" close={() => (surfacesOpen = false)}>
          <h2 class="sheet-title">Surfaces</h2>
          <div class="surface-menu">{@render surfaceItems()}</div>
        </Sheet>
      {:else if surfacesOpen}
        <div class="surface-menu" role="region" aria-label="Session surfaces">{@render surfaceItems()}</div>
      {/if}
    </div>
  {/if}
  {#if !small.current}
    {#if workspace.focused}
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
  {/if}
  {#if small.current}
    <div class="more-picker" bind:this={moreMenu}>
      <button
        class="icon-button"
        class:open={moreOpen}
        aria-haspopup="dialog"
        aria-expanded={moreOpen}
        title="More actions"
        aria-label="More actions"
        onclick={toggleMore}
      >
        <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
          <circle cx="6" cy="12" r="1.7" /><circle cx="12" cy="12" r="1.7" /><circle cx="18" cy="12" r="1.7" />
        </svg>
      </button>
      <Sheet open={moreOpen} label="More actions" close={() => (moreOpen = false)}>
        <div class="more-menu">
          <button
            class="sheet-item"
            data-action="commands"
            onclick={() => {
              moreOpen = false;
              app.paletteOpen = true;
            }}
          >Commands</button>
          {#if connection?.session}
            <button
              class="sheet-item"
              data-action="session-info"
              onclick={() => {
                moreOpen = false;
                app.sessionInfoOpen = true;
              }}
            >Session info</button>
            {#if surfaceId == null && connection.known(agent)}
              <button
                class="sheet-item"
                data-action="rename"
                onclick={() => {
                  moreOpen = false;
                  rename();
                }}
              >{agent === connection.root ? "Rename session" : "Rename agent"}</button>
            {/if}
          {/if}
          <button
            class="sheet-item"
            data-action="settings"
            onclick={() => {
              moreOpen = false;
              app.settingsOpen = true;
            }}
          >Settings</button>
        </div>
      </Sheet>
    </div>
  {:else}
    <button class="icon-button" title="Commands (Ctrl+K)" aria-label="Commands" onclick={() => (app.paletteOpen = true)}>
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="m5 7 5 5-5 5M12 17h7" /></svg>
    </button>
    <button class="icon-button" title="Settings" aria-label="Settings" onclick={() => (app.settingsOpen = true)}>
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="12" r="3" /><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z" /></svg>
    </button>
  {/if}
</header>

<style>
  header { position: sticky; top: 0; z-index: 5; background: var(--bg); display: flex; align-items: center; gap: 10px; padding: 8px 16px; font-size: var(--small); }
  header > * { white-space: nowrap; }
  .sidebar-toggle { position: relative; flex-shrink: 0; }
  .blocked-badge {
    position: absolute; top: 2px; right: 2px; width: 7px; height: 7px; border-radius: 50%;
    background: var(--warning-dot, var(--warning));
    box-shadow: 0 0 0 2px var(--bg);
  }
  .grow { flex: 1; }
  .title {
    border: 1px solid transparent; font-weight: 600; padding: 2px 6px; text-align: left;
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
  .surface-picker, .more-picker { position: static; flex-shrink: 0; display: flex; align-items: center; }
  .surface-pill {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    border: 1px solid var(--line);
    border-radius: 999px;
    padding: 2px 9px;
    font-size: var(--smaller);
    color: var(--accent);
    background: color-mix(in srgb, var(--accent) 10%, transparent);
    font-variant-numeric: tabular-nums;
  }
  .surface-pill svg { width: 12px; height: 12px; flex-shrink: 0; }
  .surface-pill:hover, .surface-pill.open { background: color-mix(in srgb, var(--accent) 18%, transparent); }
  .surface-menu {
    position: absolute;
    top: calc(100% + 4px);
    right: 12px;
    width: min(340px, calc(100% - 24px));
    z-index: 40;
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
  .icon-button.open { background: var(--soft); color: var(--fg); }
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
  .surface-split, .surface-delete { flex-shrink: 0; }
  .surface-delete:hover { color: var(--error); }
  .surface-confirm {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 8px;
    border-radius: 7px;
    background: var(--soft);
    font-size: var(--smaller);
  }
  .confirm-text {
    flex: 1;
    min-width: 0;
    color: var(--error);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .confirm-yes, .confirm-no {
    flex-shrink: 0;
    padding: 3px 9px;
    font-size: var(--smaller);
  }
  .confirm-yes { border-color: var(--error); color: var(--error); }
  @media (max-width: 760px) {
    header { gap: 0; padding: 4px 6px; border-bottom: 1px solid var(--line); }
    header .icon-button { position: relative; display: grid; place-items: center; width: 44px; height: 44px; flex-shrink: 0; color: var(--fg); }
    header .icon-button svg { width: 24px; height: 24px; }
    .blocked-badge { top: 9px; right: 7px; }
    .grow { display: none; }
    .title { flex: 1; max-width: none; overflow: visible; padding: 2px 6px; border: 0; text-align: center; line-height: 1.3; }
    .subtitle, .name span { display: block; overflow: hidden; text-overflow: ellipsis; }
    .name, .jobs-line { position: relative; border: 0; background: transparent; }
    .name { display: block; width: 100%; padding: 0; font-size: 1rem; font-weight: 600; }
    .name:disabled { color: inherit; }
    .name::after, .jobs-line::after { content: ""; position: absolute; }
    .name::after { inset: -8px 0 -20px; }
    .jobs-line { display: inline-flex; align-items: center; gap: 5px; max-width: 100%; padding: 0 10px; overflow: visible; --ring-size: 10px; --ring-stroke: 2; }
    .jobs-line::after { inset: 0 -20px -20px; }
    .subtitle { min-height: 1.3em; color: var(--muted); font-size: var(--smaller); font-weight: 400; font-variant-numeric: tabular-nums; }
    .title-input { flex: 1; min-width: 0; width: 0; min-height: 44px; }
    .surface-pill { min-height: 32px; padding: 4px 10px; }
    .surface-menu {
      position: static; width: auto; max-height: none; padding: 0; border: 0; border-radius: 0; box-shadow: none;
    }
    .surface-item { min-height: 48px; }
  }
</style>
