<script lang="ts">
  import { tick } from "svelte";
  import type { SessionEntry } from "$proxy";
  import Icon from "../Icon.svelte";
  import { listen } from "../listen.ts";
  import { programTitles, type ProgramState } from "../live.ts";
  import Sheet from "../Sheet.svelte";
  import StatusMark from "../StatusMark.svelte";
  import { app } from "../state.svelte.ts";
  import Toast from "../Toast.svelte";
  import { homeSections, type HomeSection } from "./home.ts";
  import { SessionSearch } from "./search.svelte.ts";
  import {
    act,
    archiveSession,
    deleteSession,
    entryLive,
    entryProgramStatus,
    groupProgramState,
    MAX_PER_PROJECT,
    projectLabels,
    sessionProject,
    sessionWhen,
    sidebar,
    togglePinSession,
    toggleProject,
    unarchiveSession,
    workspaceLabel,
  } from "./store.svelte.ts";

  const PAGE = 50;
  const MAX_PROJECTS = 6;
  const ACTIONS_PX = 192;
  const DRAG_THRESHOLD = 10;

  const search = new SessionSearch();
  let searchOpen = $state(sidebar.filter !== "");
  let field = $state<HTMLInputElement>();
  let limit = $state(PAGE);
  let sheet = $state<"menu" | "new" | "session" | null>(null);
  let chosen = $state<SessionEntry | null>(null);
  let confirming = $state(false);
  let opening = $state<string | null>(null);
  let revealed = $state<string | null>(null);
  let drag = $state<{ id: string; offset: number } | null>(null);
  let swiped = false;

  const projectOf = (entry: SessionEntry) => sessionProject(entry, app.options.group_by);
  const labels = $derived(projectLabels(sidebar.list.map(projectOf)));
  const labelOf = (entry: SessionEntry) => labels.get(projectOf(entry)) ?? "";
  const statusOf = (entry: SessionEntry) =>
    entryProgramStatus(entry, sidebar.live, sidebar.liveOverrides, sidebar.unread);

  const found = $derived(sidebar.list.filter((entry) =>
    (sidebar.showArchived || !sidebar.archived.has(entry.id)) && search.matches(entry, projectOf(entry), labelOf(entry))));
  const grouped = $derived(homeSections(found, {
    stateOf: (entry) => statusOf(entry).state,
    isLoaded: (entry) => entryLive(entry) != null,
    projectOf,
    pinned: sidebar.pinnedSessions,
    pinnedProjects: sidebar.pinned,
  }).map((section) => ({ ...section, ...listed(section) })));
  const total = $derived(grouped.reduce((sum, { shown }) => sum + shown.length, 0));
  const sections = $derived.by(() => {
    let left = limit;
    return grouped.map((section) => {
      const shown = section.shown.slice(0, left);
      const cut = shown.length < section.shown.length;
      left -= shown.length;
      return { ...section, shown, cut };
    }).filter(({ shown, cut }) => shown.length > 0 || !cut);
  });
  const projects = $derived.by(() => {
    const newest = [...sidebar.list].sort((a, b) => b.mtime_ms - a.mtime_ms);
    return [...new Set(newest.map(projectOf))].filter((project) => project.startsWith("/")).slice(0, MAX_PROJECTS);
  });
  const chosenLive = $derived(chosen != null && entryLive(chosen) != null);

  function listed({ project, entries }: HomeSection) {
    if (project == null || search.words.length > 0) return { shown: entries, collapsed: false, hidden: 0 };
    if (sidebar.collapsed.has(project)) return { shown: [], collapsed: true, hidden: 0 };
    if (sidebar.expanded.has(project)) return { shown: entries, collapsed: false, hidden: 0 };
    const shown = entries.filter((entry, index) => index < MAX_PER_PROJECT || ["done", "jobs"].includes(statusOf(entry).state));
    return { shown, collapsed: false, hidden: entries.length - shown.length };
  }

  function detailOf(entry: SessionEntry, inProject: boolean): string {
    const place = inProject ? workspaceLabel(entry.cwd, projectOf(entry)) : labelOf(entry);
    return [place, statusOf(entry).state === "done" ? "Unread reply" : ""].filter(Boolean).join(" · ");
  }

  async function open(id: string, cwd?: string) {
    if (opening) return;
    sheet = null;
    opening = id;
    try {
      await act().open(id, { cwd });
    } finally {
      opening = null;
    }
  }

  function tap(entry: SessionEntry) {
    if (swiped) return;
    if (revealed) revealed = null;
    else if (entry.older_core) act().fail("cannot open session: it is held by an older jig");
    else open(entry.id);
  }

  function swipe(event: PointerEvent, id: string) {
    const row = event.currentTarget as HTMLElement;
    const { clientX, clientY, pointerId } = event;
    const from = revealed === id ? -ACTIONS_PX : 0;
    swiped = false;
    row.onpointermove = (move) => {
      const dx = move.clientX - clientX;
      if (!swiped) {
        if (Math.abs(dx) < DRAG_THRESHOLD || Math.abs(dx) < Math.abs(move.clientY - clientY)) return;
        swiped = true;
        row.setPointerCapture(pointerId);
      }
      drag = { id, offset: Math.min(0, Math.max(-ACTIONS_PX, from + dx)) };
    };
    row.onpointerup = row.onpointercancel = () => {
      row.onpointermove = row.onpointerup = row.onpointercancel = null;
      if (!drag) return;
      const moved = drag.offset - from;
      if (Math.abs(moved) > ACTIONS_PX / 4) revealed = moved < 0 ? id : null;
      drag = null;
    };
  }

  const offsetOf = (id: string) => (drag?.id === id ? drag.offset : revealed === id ? -ACTIONS_PX : 0);

  function toggleArchived(id: string) {
    revealed = null;
    if (sidebar.archived.has(id)) unarchiveSession(id);
    else archiveSession(id);
  }

  async function toggleSearch() {
    searchOpen = !searchOpen;
    if (!searchOpen) sidebar.filter = "";
    await tick();
    field?.focus();
  }

  async function remove(id: string) {
    sheet = null;
    const error = await deleteSession(id);
    if (error) act().fail(`cannot delete session: ${error}`);
  }
</script>

{#snippet dot(state: ProgramState)}
  <span class="dot" title={programTitles[state]}>{#if state === "jobs"}<StatusMark state="background" />{/if}</span>
{/snippet}

<div class="home">
  <header>
    <div class="bar">
      <h1>Sessions</h1>
      <button type="button" class="icon-button" class:on={searchOpen} aria-label="Search sessions" aria-expanded={searchOpen} onclick={toggleSearch}>
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="11" cy="11" r="6.5" /><path d="m16 16 4.5 4.5" /></svg>
      </button>
      <button type="button" class="icon-button" aria-label="More actions" aria-haspopup="dialog" onclick={() => (sheet = "menu")}>
        <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><circle cx="5" cy="12" r="1.8" /><circle cx="12" cy="12" r="1.8" /><circle cx="19" cy="12" r="1.8" /></svg>
      </button>
    </div>
    {#if searchOpen}
      <input
        type="search"
        bind:this={field}
        bind:value={sidebar.filter}
        placeholder="Search projects or transcripts"
        aria-label="Search projects or transcripts"
        autocomplete="off"
        spellcheck="false"
      />
    {/if}
  </header>

  <div class="list">
    {#each sections as section (section.project == null ? section.title : `project:${section.project}`)}
      {@const { project, collapsed } = section}
      {@const state = collapsed ? groupProgramState(section.entries) : null}
      <section>
        {#if project == null}
          <h2>{section.title}</h2>
        {:else}
          <h2>
            <button type="button" class="project" aria-expanded={!collapsed} onclick={() => toggleProject(project)}>
              <Icon name={collapsed ? "chevron-right" : "chevron-down"} class="chevron" />
              <span class="project-name">{labels.get(project) ?? project}</span>
              {#if collapsed}
                {#if state}<span class="{state} state">{@render dot(state)}</span>{/if}
                <span class="count">{section.entries.length}</span>
              {/if}
            </button>
          </h2>
        {/if}
        {#each section.shown as entry (entry.id)}
          {@const detail = detailOf(entry, project != null)}
          {@const status = statusOf(entry)}
          {@const pinned = sidebar.pinnedSessions.has(entry.id)}
          {@const snippet = search.hits[entry.id]}
          <div class="row">
            <div class="actions" onfocusin={() => (revealed = entry.id)}>
              <button
                type="button"
                aria-label="More actions for the session"
                onclick={() => {
                  revealed = null;
                  chosen = entry;
                  confirming = false;
                  sheet = "session";
                }}
              >
                <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                  <circle cx="5" cy="12" r="1.7" /><circle cx="12" cy="12" r="1.7" /><circle cx="19" cy="12" r="1.7" />
                </svg>
              </button>
              <button
                type="button"
                aria-label={pinned ? "Unpin session" : "Pin session"}
                onclick={() => {
                  revealed = null;
                  togglePinSession(entry.id);
                }}
              >
                <svg viewBox="0 0 24 24" fill={pinned ? "currentColor" : "none"} stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                  <path d="M12 17v5M9 4h6l-1 6 3 3v1H7v-1l3-3Z" />
                </svg>
              </button>
              <button
                type="button"
                aria-label={sidebar.archived.has(entry.id) ? "Unarchive session" : "Archive session"}
                onclick={() => toggleArchived(entry.id)}
              >
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                  <rect x="3" y="4" width="18" height="4" rx="1" /><path d="M5 8v10a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8" />
                  <path d={sidebar.archived.has(entry.id) ? "M12 17v-5M9.5 14.5 12 12l2.5 2.5" : "M10 12h4"} />
                </svg>
              </button>
            </div>
            <button
              type="button"
              class="session {status.state}"
              class:unloaded={!entryLive(entry)}
              class:dragging={drag?.id === entry.id}
              class:opening={opening === entry.id}
              data-session={entry.id}
              style:transform={offsetOf(entry.id) ? `translateX(${offsetOf(entry.id)}px)` : undefined}
              {@attach listen("pointerdown", (event) => swipe(event, entry.id))}
              onclick={() => tap(entry)}
            >
              {@render dot(status.state)}
              <span class="text">
                <span class="name">{entry.title || entry.preview || "Untitled"}</span>
                {#if status.activity || snippet || detail}
                  <span class="detail">{status.activity || snippet || detail}</span>
                {/if}
              </span>
              <span class="when">{opening === entry.id ? "Opening…" : sessionWhen(entry.mtime_ms)}</span>
            </button>
          </div>
        {/each}
        {#if project != null && !collapsed && !section.cut && search.words.length === 0}
          {#if sidebar.expanded.has(project) && section.entries.length > MAX_PER_PROJECT}
            <button type="button" class="more" onclick={() => sidebar.expanded.delete(project)}>Show less</button>
          {:else if !sidebar.expanded.has(project) && section.hidden > 0}
            <button type="button" class="more" onclick={() => sidebar.expanded.add(project)}>Show {section.hidden} more</button>
          {/if}
        {/if}
      </section>
    {:else}
      {#if sidebar.listed}
        <p class="empty">{search.searching ? "Searching transcripts…" : search.words.length > 0 ? "No matching sessions" : "No sessions yet"}</p>
      {/if}
    {/each}
    {#if total > limit}
      <button type="button" class="more" onclick={() => (limit += PAGE)}>Show more sessions</button>
    {/if}
  </div>

  <div class="foot">
    <Toast />
    <button type="button" class="new" onclick={() => (sheet = "new")}>
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M12 5v14M5 12h14" /></svg>
      {opening === "new" ? "Opening…" : "New"}
    </button>
  </div>
</div>

<Sheet open={sheet === "menu"} label="More actions" close={() => (sheet = null)}>
  <button
    type="button"
    class="sheet-item"
    onclick={() => {
      sheet = null;
      app.settingsOpen = true;
    }}>Settings</button>
  {#if sidebar.archived.size > 0}
    <button
      type="button"
      class="sheet-item"
      onclick={() => {
        sheet = null;
        sidebar.showArchived = !sidebar.showArchived;
      }}>{sidebar.showArchived ? "Hide archived sessions" : "Show archived sessions"}</button>
  {/if}
  <a class="sheet-item" href="docs.html" target="_blank">Documentation</a>
</Sheet>

<Sheet open={sheet === "new"} label="New session" close={() => (sheet = null)}>
  <h2 class="sheet-title">New session</h2>
  {#each projects as project (project)}
    <button type="button" class="sheet-item" onclick={() => open("new", project)}>{labels.get(project)}</button>
  {/each}
  <button
    type="button"
    class="sheet-item"
    onclick={() => {
      sheet = null;
      act().openDirPicker();
    }}>Other directory…</button>
</Sheet>

<Sheet open={sheet === "session"} label="Session actions" close={() => (sheet = null)}>
  {#if chosen}
    {@const { id } = chosen}
    {@const project = projectOf(chosen)}
    <h2 class="sheet-title">{chosen.title || chosen.preview || "Untitled"}</h2>
    {#if project.startsWith("/")}
      <button type="button" class="sheet-item" onclick={() => open("new", project)}>New session in {labelOf(chosen)}</button>
    {/if}
    {#if chosenLive && !chosen.older_core}
      <button
        type="button"
        class="sheet-item"
        onclick={() => {
          sheet = null;
          act().unload(id);
        }}>Unload session</button>
    {:else if !chosenLive && !chosen.locked && id !== sidebar.current}
      <button type="button" class="sheet-item danger" onclick={() => (confirming ? remove(id) : (confirming = true))}
        >{confirming ? "Tap again to delete permanently" : "Delete session"}</button>
    {/if}
  {/if}
</Sheet>

<style>
  .home { position: fixed; inset: 0; z-index: 6; overflow-y: auto; background: var(--bg); }
  header { position: sticky; top: 0; z-index: 2; padding: 8px 6px 8px 16px; background: var(--bg); }
  .bar { display: flex; align-items: center; }
  h1 { flex: 1; margin: 0; font-size: 1.75rem; line-height: 1.3; }
  .icon-button { display: grid; place-items: center; width: 44px; height: 44px; color: var(--fg); }
  .icon-button svg { width: 24px; height: 24px; }
  .icon-button.on { color: var(--accent); }
  input { width: calc(100% - 10px); min-height: 44px; margin-top: 4px; padding: 8px 12px; border-radius: 12px; background: var(--soft); }
  .list { padding-bottom: calc(96px + env(safe-area-inset-bottom)); }
  section h2 { margin: 0; padding: 14px 16px 6px; color: var(--muted); font-size: var(--smaller); font-weight: 600; }
  section h2:has(.project) { padding: 6px 0 0; }
  .project {
    display: flex; align-items: center; gap: 8px; width: 100%; min-height: 44px; padding: 0 16px;
    border: 0; border-radius: 0; color: inherit; font: inherit; text-align: left;
  }
  .project-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .count { margin-left: auto; font-weight: 400; }
  .row { position: relative; overflow: hidden; border-bottom: 1px solid var(--line); }
  .actions { position: absolute; inset: 0 0 0 auto; display: flex; width: 192px; }
  .actions button {
    display: grid; place-items: center; flex: 1; padding: 0; border: 0; border-radius: 0;
    background: var(--soft); color: var(--fg);
  }
  .actions button:active { background: var(--line); }
  .actions svg { width: 22px; height: 22px; }
  .session {
    position: relative; display: flex; align-items: center; gap: 12px; width: 100%; min-height: 56px; padding: 10px 16px;
    border: 0; border-radius: 0; background: var(--bg); text-align: left;
    touch-action: pan-y; user-select: none; -webkit-user-select: none; transition: transform .2s ease-out;
  }
  .session.dragging { transition: none; }
  .session:active, .session.opening { background: var(--soft); }
  .session.blocked { background: color-mix(in srgb, var(--warning-dot) 12%, var(--bg)); }
  .dot { display: grid; place-content: center; width: 9px; height: 9px; border-radius: 50%; flex-shrink: 0; }
  .blocked .dot { background: var(--warning-dot); }
  .working .dot { background: var(--accent); animation: pulse 1.6s ease-in-out infinite; }
  .error .dot { background: var(--error); }
  .done .dot { background: var(--added); }
  .jobs .dot { color: var(--muted); --ring-size: 10px; --ring-stroke: 2; }
  .session, .session.error { color: var(--fg); }
  .text { flex: 1; min-width: 0; }
  .name, .detail { display: block; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .name { font-size: 1rem; font-weight: 600; }
  .unloaded .name { color: var(--muted); font-weight: 500; }
  .detail { color: var(--muted); font-size: var(--small); }
  .blocked .detail { color: var(--warning); }
  .error .detail { color: var(--error); }
  .when { flex-shrink: 0; color: var(--muted); font-size: var(--smaller); }
  .unloaded .when { color: var(--faint); }
  .empty { padding: 24px 16px; color: var(--muted); text-align: center; }
  .more { display: block; width: 100%; min-height: 48px; border: 0; color: var(--accent); }
  .foot { position: fixed; right: 0; bottom: 0; left: 0; z-index: 3; pointer-events: none; }
  .new {
    position: absolute; right: 16px; bottom: calc(20px + env(safe-area-inset-bottom)); pointer-events: auto;
    display: flex; align-items: center; gap: 8px; min-height: 50px; padding: 0 20px;
    border: 0; border-radius: 25px; background: var(--fg); color: var(--bg); font-weight: 600;
    box-shadow: 0 4px 14px rgb(0 0 0 / 22%);
  }
  .new svg { width: 20px; height: 20px; }
</style>
