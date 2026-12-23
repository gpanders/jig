<script lang="ts">
  import { SvelteSet } from "svelte/reactivity";
  import Icon from "../Icon.svelte";
  import { rootId } from "../ids.ts";
  import { agentState, liveOf, programStatusOf, programTitles, stateLabel, type ProgramState } from "../live.ts";
  import type { SessionEntry } from "$proxy";
  import { app, small } from "../state.svelte.ts";
  import { MAX_FINISHED_AGENTS, partitionAgents, visibleFinishedAgents, type AgentRow } from "./agents.ts";
  import {
    act,
    archiveSession,
    deleteSession,
    entryLive,
    entryProgramStatus,
    groupProgramState,
    narrow,
    projectLabels,
    searchSessions,
    sessionCreatedMs,
    sessionProject,
    sessionWhen,
    setSortBy,
    sidebar,
    sortChoices,
    sortLabels,
    togglePinProject,
    togglePinSession,
    toggleProject,
    toggleSortReverse,
    unarchiveSession,
    workspaceLabel,
    type SessionAgentInfo,
    type SortBy,
  } from "./store.svelte.ts";

  const MAX_PER_PROJECT = 5;

  const titles = programTitles;

  interface ProjectGroup {
    project: string;
    label: string;
    entries: SessionEntry[];
    programState: Exclude<ProgramState, "idle"> | null;
    newestId: string;
    newestMtime: number;
  }

  function cmpIdDesc(a: string, b: string): number {
    return a === b ? 0 : a > b ? -1 : 1;
  }

  function compareSessions(a: SessionEntry, b: SessionEntry): number {
    const aPinned = sidebar.pinnedSessions.has(a.id);
    const bPinned = sidebar.pinnedSessions.has(b.id);
    if (aPinned !== bPinned) return aPinned ? -1 : 1;
    const dir = sidebar.sortReverse ? -1 : 1;
    if (sidebar.sortBy === "updated" && a.mtime_ms !== b.mtime_ms) {
      return (b.mtime_ms - a.mtime_ms) * dir;
    }
    return cmpIdDesc(a.id, b.id) * dir;
  }

  function compareGroups(a: ProjectGroup, b: ProjectGroup): number {
    const aPinned = sidebar.pinned.has(a.project);
    const bPinned = sidebar.pinned.has(b.project);
    if (aPinned !== bPinned) return aPinned ? -1 : 1;
    const dir = sidebar.sortReverse ? -1 : 1;
    if (sidebar.sortBy === "name") {
      const byLabel = a.label.localeCompare(b.label, undefined, { sensitivity: "base" });
      if (byLabel !== 0) return byLabel * dir;
      return a.project.localeCompare(b.project) * dir;
    }
    if (sidebar.sortBy === "updated" && a.newestMtime !== b.newestMtime) {
      return (b.newestMtime - a.newestMtime) * dir;
    }
    const byId = cmpIdDesc(a.newestId, b.newestId);
    if (byId !== 0) return byId * dir;
    return a.project.localeCompare(b.project) * dir;
  }

  function entryTimestamp(entry: SessionEntry): number {
    if (sidebar.sortBy === "updated") return entry.mtime_ms;
    return sessionCreatedMs(entry.id) ?? entry.mtime_ms;
  }

  const sortDirectionLabel = $derived(
    sidebar.sortBy === "name"
      ? sidebar.sortReverse ? "Z to A (click to reverse)" : "A to Z (click to reverse)"
      : sidebar.sortReverse ? "Oldest first (click to reverse)" : "Newest first (click to reverse)",
  );

  const finishedOpen = new SvelteSet<string>();
  const finishedExpanded = new SvelteSet<string>();

  function toggleFinishedOpen(sessionId: string) {
    if (finishedOpen.has(sessionId)) finishedOpen.delete(sessionId);
    else finishedOpen.add(sessionId);
  }

  function toggleFinishedExpanded(sessionId: string) {
    if (finishedExpanded.has(sessionId)) finishedExpanded.delete(sessionId);
    else finishedExpanded.add(sessionId);
  }

  const filterWords = $derived(sidebar.filter.trim().toLowerCase().split(/\s+/).filter(Boolean));
  const archivedCount = $derived(sidebar.list.filter((entry) => sidebar.archived.has(entry.id)).length);
  let confirmingDelete = $state<string | null>(null);
  let deleting = $state<string | null>(null);
  let unloading = $state<string | null>(null);
  let transcriptHits = $state<Record<string, string>>({});
  let searching = $state(false);
  let searchSeq = 0;

  $effect(() => {
    const query = sidebar.filter.trim();
    if (query.length < 2) {
      searchSeq++;
      transcriptHits = {};
      searching = false;
      return;
    }
    const mySeq = ++searchSeq;
    searching = true;
    const timer = setTimeout(() => {
      searchSessions(query).then((hits) => {
        if (mySeq !== searchSeq) return;
        transcriptHits = hits;
        searching = false;
      });
    }, 180);
    return () => clearTimeout(timer);
  });

  const groups = $derived.by((): ProjectGroup[] => {
    const byProject = new Map<string, SessionEntry[]>();
    for (const entry of sidebar.list) {
      if (!sidebar.showArchived && sidebar.archived.has(entry.id) && entry.id !== sidebar.current) continue;
      const project = sessionProject(entry, app.options.group_by);
      byProject.set(project, [...(byProject.get(project) ?? []), entry]);
    }
    const labels = projectLabels(byProject.keys());
    const result: ProjectGroup[] = [];
    for (const [project, entries] of byProject) {
      const label = labels.get(project) ?? (project || "Other");
      const matched = filterWords.length === 0
        ? entries
        : entries.filter((entry) => {
            if (entry.id in transcriptHits) return true;
            const haystack = `${label} ${project} ${entry.cwd} ${entry.title} ${entry.preview}`.toLowerCase();
            return filterWords.every((word) => haystack.includes(word));
          });
      if (matched.length === 0) continue;
      const sorted = [...matched].sort(compareSessions);
      let newestId = "";
      let newestMtime = -Infinity;
      for (const entry of entries) {
        if (entry.id > newestId) newestId = entry.id;
        if (entry.mtime_ms > newestMtime) newestMtime = entry.mtime_ms;
      }
      result.push({
        project,
        label,
        entries: sorted,
        programState: groupProgramState(matched, sidebar.live, sidebar.liveOverrides, sidebar.unread),
        newestId,
        newestMtime,
      });
    }
    result.sort(compareGroups);
    return result;
  });

  function visibleEntries(group: ProjectGroup): { shown: SessionEntry[]; hidden: number } {
    if (filterWords.length > 0 || sidebar.expanded.has(group.project) || group.entries.length <= MAX_PER_PROJECT) {
      return { shown: group.entries, hidden: 0 };
    }
    const pinnedCount = group.entries.filter((entry) => sidebar.pinnedSessions.has(entry.id)).length;
    const limit = Math.max(MAX_PER_PROJECT, pinnedCount);
    const shown = group.entries.slice(0, limit);
    if (!shown.some((entry) => entry.id === sidebar.current)) {
      const active = group.entries.find((entry) => entry.id === sidebar.current);
      if (active) shown.push(active);
    }
    for (const entry of group.entries) {
      if (shown.includes(entry)) continue;
      const state = entryProgramStatus(entry, sidebar.live, sidebar.liveOverrides, sidebar.unread).state;
      if (state === "blocked" || state === "done") shown.push(entry);
    }
    return { shown, hidden: group.entries.length - shown.length };
  }

  function picked() {
    if (narrow.matches) act().show(false);
  }

  // Alt-click opens the pick in a split, where the screen has room for one.
  const inSplit = (event: MouseEvent) => event.altKey && !narrow.matches;
  const inNewTab = (event: MouseEvent) => event.metaKey || event.ctrlKey;

  function choose(entry: SessionEntry, event: MouseEvent) {
    if (entry.older_core) {
      act().fail("cannot open session: it is held by an older jig");
      return;
    }
    if (inNewTab(event)) {
      act().open(entry.id, { inTab: true });
      picked();
      return;
    }
    if (inSplit(event)) {
      act().open(entry.id, { inSplit: true });
      picked();
      return;
    }
    if (event.detail > 1) return;
    if (entry.id === sidebar.current) act().view(null);
    else act().open(entry.id);
    picked();
  }

  function openInTab(entry: SessionEntry, fromDoubleClick = false) {
    if (entry.older_core) {
      act().fail("cannot open session: it is held by an older jig");
      return;
    }
    act().open(entry.id, { inTab: true, fromDoubleClick });
    picked();
  }

  function newIn(cwd?: string) {
    act().open("new", { cwd });
    picked();
  }

  async function confirmDelete(id: string) {
    deleting = id;
    const err = await deleteSession(id);
    deleting = null;
    confirmingDelete = null;
    if (err) act().fail(`cannot delete session: ${err}`);
  }

  async function unload(id: string) {
    unloading = id;
    try {
      await act().unload(id);
    } finally {
      if (unloading === id) unloading = null;
    }
  }

  function toggleAgents(event: Event, sessionId: string) {
    event.stopPropagation();
    if (sidebar.agentsClosed.has(sessionId)) sidebar.agentsClosed.delete(sessionId);
    else sidebar.agentsClosed.add(sessionId);
  }

  let dragging = $state(false);

  function resize(event: PointerEvent) {
    const edge = event.currentTarget as HTMLElement;
    const left = edge.parentElement!.getBoundingClientRect().left;
    const width = (x: number) => Math.round(Math.min(Math.max(x - left, 180), innerWidth * 0.6));
    edge.setPointerCapture(event.pointerId);
    dragging = true;
    edge.onpointermove = (move) => act().resize(width(move.clientX), false);
    edge.onpointerup = edge.onpointercancel = (end) => {
      edge.onpointermove = edge.onpointerup = edge.onpointercancel = null;
      dragging = false;
      act().resize(width(end.clientX), true);
    };
  }

  $effect(() => {
    document.body.classList.toggle("resizing", dragging);
    return () => document.body.classList.remove("resizing");
  });

  let aside: HTMLElement;

  function outside(event: MouseEvent) {
    if (narrow.matches && !event.composedPath().includes(aside)) act().show(false);
  }
</script>

<svelte:document onclick={outside} />

{#snippet agentButton(row: AgentRow, info: SessionAgentInfo)}
  {@const key = rootId(row.agent.id)}
  {@const run = info.runOf(row.agent.id)}
  {@const live = liveOf(run)}
  {@const program = programStatusOf(live, sidebar.unread.has(key))}
  {@const hasJobs = info.busyAgents.has(key)}
  <button
    type="button"
    class="session agent"
    class:current={row.agent.id === sidebar.viewing}
    class:blocked={program.state === "blocked"}
    style:padding-left="{8 + 16 * row.depth}px"
    title={row.agent.id}
    onclick={(event) => {
      if (inNewTab(event)) act().newTab(row.agent.id);
      else if (inSplit(event)) act().split(row.agent.id);
      else if (event.detail <= 1) act().view(row.agent.id);
      picked();
    }}
    ondblclick={() => {
      act().newTab(row.agent.id, { fromDoubleClick: true });
      picked();
    }}
    onauxclick={(event) => {
      if (event.button === 1) {
        event.preventDefault();
        act().newTab(row.agent.id);
        picked();
      }
    }}
  >
    <span
      class="live {program.state}"
      class:jobs={program.state === "idle" && hasJobs}
      title={program.state === "done" ? titles.done : stateLabel(agentState(run, hasJobs))}
    ></span>
    <span class="text">
      <span class="name">{row.agent.title || row.agent.name}</span>
      {#if live.activity}
        <span class="activity" class:error={live.state === "error"} class:blocked={live.state === "blocked"}>{live.activity}</span>
      {/if}
    </span>
  </button>
{/snippet}

<aside bind:this={aside}>
  <div class="brand">
    <span>jig</span><span class="grow"></span>
    <a class="icon-button" href="docs.html" target="_blank" title="Documentation" aria-label="Documentation">
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
        <path d="M4 5.5A1.5 1.5 0 0 1 5.5 4H11v16H5.5A1.5 1.5 0 0 1 4 18.5zM20 5.5A1.5 1.5 0 0 0 18.5 4H13v16h5.5a1.5 1.5 0 0 0 1.5-1.5z" />
      </svg>
    </a>
    <button
      class="icon-button"
      title={sidebar.cwd ? `New session in ${sidebar.cwd}` : "New session"}
      aria-label="New session"
      onclick={() => (sidebar.cwd ? newIn(sidebar.cwd) : act().openDirPicker())}
    >
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M12 5v14M5 12h14" /></svg>
    </button>
    <button
      class="icon-button"
      title="New session in directory…"
      aria-label="New session in directory"
      onclick={() => {
        act().openDirPicker();
        picked();
      }}
    >
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
        <path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2Z" />
        <path d="M12 10v6M9 13h6" />
      </svg>
    </button>
    <button class="icon-button" title="Hide sessions" aria-label="Hide sessions" onclick={() => act().show(false)}>
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"
        ><rect x="3" y="4" width="18" height="16" rx="2" /><path d="M9 4v16" /></svg
      >
    </button>
  </div>
  <div class="filter">
    <input
      type="search"
      bind:value={sidebar.filter}
      placeholder="Search projects or transcripts"
      aria-label="Search projects or transcripts"
      autocomplete="off"
      spellcheck="false"
    />
  </div>
  <div class="sort-bar">
    <span class="sort-label">Sort</span>
    <select
      class="sort-select"
      aria-label="Sort sessions by"
      value={sidebar.sortBy}
      onchange={(event) => setSortBy((event.currentTarget as HTMLSelectElement).value as SortBy)}
    >
      {#each sortChoices as choice (choice)}
        <option value={choice}>{sortLabels[choice]}</option>
      {/each}
    </select>
    <button
      type="button"
      class="icon-button sort-dir"
      class:reversed={sidebar.sortReverse}
      title={sortDirectionLabel}
      aria-label={sortDirectionLabel}
      onclick={toggleSortReverse}
    >
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"
        ><path d="M12 5v14M6 13l6 6 6-6" /></svg
      >
    </button>
  </div>
  <nav>
    {#each groups as group (group.project)}
      {@const collapsed = filterWords.length === 0 && sidebar.collapsed.has(group.project)}
      {@const page = visibleEntries(group)}
      <div class="project">
        <div class="project-row">
          <button
            type="button"
            class="project-header"
            class:blocked={collapsed && group.programState === "blocked"}
            aria-expanded={!collapsed}
            title={group.project || "Other"}
            onclick={() => toggleProject(group.project)}
          >
            <span class="twisty"><Icon name={!collapsed ? "chevron-down" : "chevron-right"} class="chevron" /></span>
            {#if collapsed && group.programState}
              <span class="live {group.programState}" title={titles[group.programState]}></span>
            {/if}
            <span class="project-name">{group.label}</span>
            {#if collapsed}
              <span class="project-count">{group.entries.length}</span>
            {/if}
          </button>
          {#if group.project}
            {@const pinned = sidebar.pinned.has(group.project)}
            <button
              type="button"
              class="icon-button project-pin"
              class:pinned
              title={pinned ? `Unpin ${group.label}` : `Pin ${group.label}`}
              aria-label={pinned ? `Unpin ${group.label}` : `Pin ${group.label}`}
              aria-pressed={pinned}
              onclick={() => togglePinProject(group.project)}
            >
              <svg viewBox="0 0 24 24" fill={pinned ? "currentColor" : "none"} stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
                <path d="M12 17v5M9 4h6l-1 6 3 3v1H7v-1l3-3Z" />
              </svg>
            </button>
            {#if group.project.startsWith("/")}
              <button
                type="button"
                class="icon-button project-add"
                title="New session in {group.label}"
                aria-label="New session in {group.label}"
                onclick={() => newIn(group.project)}
              >
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"
                  ><path d="M12 5v14M5 12h14" /></svg
                >
              </button>
            {/if}
          {/if}
        </div>
        {#if !collapsed}
          {#each page.shown as entry (entry.id)}
            {@const current = entry.id === sidebar.current}
            {@const status = entryLive(entry, sidebar.live, sidebar.liveOverrides)}
            {@const info = sidebar.sessionAgents[entry.id]}
            {@const hasChildren = Boolean(info && info.agents.some((agent) => agent.parent))}
            {@const agentsOpen = hasChildren && !sidebar.agentsClosed.has(entry.id)}
            {@const shownStatus = agentsOpen && info ? liveOf(info.runOf(entry.id)) : status}
            {@const program = programStatusOf(shownStatus, sidebar.unread.has(entry.id))}
            {@const agentGroups = agentsOpen && info
              ? partitionAgents(info.agents, entry.id, current ? sidebar.viewing : null, info.busyAgents, info.runOf, sidebar.unread)
              : null}
            {@const ws = workspaceLabel(entry.cwd, group.project)}
            {@const snippet = filterWords.length > 0 ? transcriptHits[entry.id] ?? "" : ""}
            {@const pinnedSession = sidebar.pinnedSessions.has(entry.id)}
            {@const archived = sidebar.archived.has(entry.id)}
            {@const canDelete = !status && !entry.locked && !current}
            {#if confirmingDelete === entry.id}
              <div class="confirm-row">
                <span class="confirm-text">Delete session?</span>
                <button
                  type="button"
                  class="confirm-yes"
                  disabled={deleting === entry.id}
                  onclick={() => confirmDelete(entry.id)}
                >
                  {deleting === entry.id ? "Deleting…" : "Delete"}
                </button>
                <button type="button" class="confirm-no" onclick={() => (confirmingDelete = null)}>Cancel</button>
              </div>
            {:else}
              <div
                class="session-row"
                class:current={current && !sidebar.viewing}
                class:blocked={program.state === "blocked"}
                class:unloaded={!status}
                class:archived
              >
                <button
                  type="button"
                  class="session"
                  data-session={entry.id}
                  title={entry.older_core ? `${entry.id} (held by an older jig)` : entry.cwd || entry.id}
                  onclick={(event) => choose(entry, event)}
                  ondblclick={() => openInTab(entry, true)}
                  onauxclick={(event) => {
                    if (event.button === 1) {
                      event.preventDefault();
                      openInTab(entry);
                    }
                  }}
                >
                  <span
                    class="live {program.state === 'idle' ? 'none' : program.state}"
                    title={program.state === "idle" ? undefined : titles[program.state]}
                  ></span>
                  <span class="text">
                    <span class="name" class:untitled={!entry.title && !entry.preview}
                      >{entry.title || entry.preview || "Untitled"}</span
                    >
                    {#if shownStatus?.activity}
                      <span class="activity" class:error={shownStatus.state === "error"} class:blocked={shownStatus.state === "blocked"}>{shownStatus.activity}</span>
                    {/if}
                    {#if snippet}
                      <span class="snippet" title={snippet}>{snippet}</span>
                    {/if}
                    {#if ws}
                      <span class="where" title={entry.cwd}>{ws}</span>
                    {/if}
                  </span>
                  {#if hasChildren}
                    <span
                      class="twisty"
                      role="button"
                      tabindex="0"
                      title={agentsOpen ? "Hide child agents" : "Show child agents"}
                      onclick={(event) => toggleAgents(event, entry.id)}
                      onkeydown={(event) => (event.key === "Enter" || event.key === " ") && toggleAgents(event, entry.id)}
                    ><Icon name={agentsOpen ? "chevron-down" : "chevron-right"} class="chevron" /></span>
                  {/if}
                  {#if pinnedSession}
                    <svg class="pin-mark" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                      <path d="M12 17v5M9 4h6l-1 6 3 3v1H7v-1l3-3Z" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" />
                    </svg>
                  {/if}
                  <span class="when">{sessionWhen(entryTimestamp(entry))}</span>
                </button>
                <div class="session-actions">
                  {#if !entry.older_core}
                    <button
                      type="button"
                      class="icon-button row-action tab-session"
                      title="Open in new tab"
                      aria-label="Open in new tab"
                      onclick={() => openInTab(entry)}
                    >
                      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                        <rect x="3" y="4" width="18" height="16" rx="2" />
                        <path d="M3 9h18M12 12v5M9.5 14.5h5" />
                      </svg>
                    </button>
                  {/if}
                  {#if !small.current && !entry.older_core}
                    <button
                      type="button"
                      class="icon-button row-action split-session"
                      title="Open in split"
                      aria-label="Open in split"
                      onclick={() => {
                        act().open(entry.id, { inSplit: true });
                        picked();
                      }}
                    >
                      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">
                        <rect x="3" y="4" width="18" height="16" rx="2" /><path d="M12 4v16" />
                      </svg>
                    </button>
                  {/if}
                  <button
                    type="button"
                    class="icon-button row-action"
                    class:pinned={pinnedSession}
                    title={pinnedSession ? "Unpin session" : "Pin session"}
                    aria-label={pinnedSession ? "Unpin session" : "Pin session"}
                    aria-pressed={pinnedSession}
                    onclick={() => togglePinSession(entry.id)}
                  >
                    <svg viewBox="0 0 24 24" fill={pinnedSession ? "currentColor" : "none"} stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
                      <path d="M12 17v5M9 4h6l-1 6 3 3v1H7v-1l3-3Z" />
                    </svg>
                  </button>
                  {#if archived}
                    <button
                      type="button"
                      class="icon-button row-action"
                      title="Unarchive session"
                      aria-label="Unarchive session"
                      onclick={() => unarchiveSession(entry.id)}
                    >
                      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
                        <rect x="3" y="4" width="18" height="4" rx="1" /><path d="M5 8v10a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8" />
                        <path d="M12 17v-5M9.5 14.5 12 12l2.5 2.5" />
                      </svg>
                    </button>
                  {:else}
                    <button
                      type="button"
                      class="icon-button row-action"
                      title="Archive session"
                      aria-label="Archive session"
                      onclick={() => archiveSession(entry.id)}
                    >
                      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
                        <rect x="3" y="4" width="18" height="4" rx="1" /><path d="M5 8v10a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8" />
                        <path d="M10 12h4" />
                      </svg>
                    </button>
                  {/if}
                  {#if status && !entry.older_core}
                    <button
                      type="button"
                      class="icon-button row-action unload-session"
                      title="Unload session"
                      aria-label="Unload session"
                      disabled={unloading === entry.id}
                      onclick={() => unload(entry.id)}
                    >
                      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                        <path d="M12 3v9" />
                        <path d="M6.8 6.8a8 8 0 1 0 10.4 0" />
                      </svg>
                    </button>
                  {/if}
                  {#if canDelete}
                    <button
                      type="button"
                      class="icon-button row-action danger"
                      title="Delete session"
                      aria-label="Delete session"
                      onclick={() => (confirmingDelete = entry.id)}
                    >
                      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
                        <path d="M4 7h16M9 7V5a1 1 0 0 1 1-1h4a1 1 0 0 1 1 1v2M6 7l1 13a1 1 0 0 0 1 1h8a1 1 0 0 0 1-1l1-13" />
                      </svg>
                    </button>
                  {/if}
                </div>
              </div>
            {/if}
            {#if agentGroups && info}
              {@const isFinishedOpen = finishedOpen.has(entry.id)}
              {@const isFinishedExpanded = finishedExpanded.has(entry.id)}
              {@const finishedPage = visibleFinishedAgents(agentGroups.finished, isFinishedExpanded)}
              {#each agentGroups.active as row (row.agent.id)}
                {@render agentButton(row, info)}
              {/each}
              {#if agentGroups.finished.length > 0}
                <button
                  type="button"
                  class="finished-toggle"
                  aria-expanded={isFinishedOpen}
                  onclick={() => toggleFinishedOpen(entry.id)}
                >
                  <span class="twisty"><Icon name={isFinishedOpen ? "chevron-down" : "chevron-right"} class="chevron" /></span>
                  <span>{agentGroups.finished.length} finished</span>
                </button>
                {#if isFinishedOpen}
                  {#each finishedPage.shown as row (row.agent.id)}
                    {@render agentButton(row, info)}
                  {/each}
                  {#if finishedPage.hidden > 0}
                    <button
                      type="button"
                      class="more agent-more"
                      onclick={() => toggleFinishedExpanded(entry.id)}
                    >
                      Show {finishedPage.hidden} more
                    </button>
                  {:else if isFinishedExpanded && agentGroups.finished.length > MAX_FINISHED_AGENTS}
                    <button
                      type="button"
                      class="more agent-more"
                      onclick={() => toggleFinishedExpanded(entry.id)}
                    >
                      Show less
                    </button>
                  {/if}
                {/if}
              {/if}
            {/if}
          {/each}
          {#if page.hidden > 0}
            <button
              type="button"
              class="more"
              onclick={() => sidebar.expanded.add(group.project)}
            >
              Show {page.hidden} more
            </button>
          {:else if filterWords.length === 0 && sidebar.expanded.has(group.project) && group.entries.length > MAX_PER_PROJECT}
            <button
              type="button"
              class="more"
              onclick={() => sidebar.expanded.delete(group.project)}
            >
              Show less
            </button>
          {/if}
        {/if}
      </div>
    {:else}
      <div class="empty">
        {searching ? "Searching transcripts…" : filterWords.length > 0 ? "No matching sessions" : "No sessions yet"}
      </div>
    {/each}
    {#if archivedCount > 0}
      <button
        type="button"
        class="archived-toggle"
        onclick={() => (sidebar.showArchived = !sidebar.showArchived)}
      >
        {sidebar.showArchived ? "Hide archived" : `Show ${archivedCount} archived`}
      </button>
    {/if}
  </nav>
  <div
    class="edge"
    class:dragging
    role="separator"
    aria-orientation="vertical"
    title="Drag to resize. Double-click to reset."
    onpointerdown={resize}
    ondblclick={() => act().resize(250, true)}
  ></div>
</aside>

<style>
  aside {
    position: relative; width: var(--sidebar-width, 250px); max-width: 60vw; flex-shrink: 0;
    display: flex; flex-direction: column;
    background: var(--panel); border-right: 1px solid var(--line); font-size: var(--small);
  }
  @media (max-width: 760px) {
    aside { position: absolute; z-index: 6; top: 0; bottom: 0; left: 0; box-shadow: 0 0 24px rgb(0 0 0 / 20%); }
  }
  .edge { position: absolute; z-index: 1; top: 0; bottom: 0; right: -3px; width: 6px; cursor: col-resize; touch-action: none; }
  .edge:hover, .edge.dragging { background: var(--accent); opacity: .4; }
  :global(body.resizing) { cursor: col-resize; user-select: none; }
  .brand { display: flex; align-items: center; gap: 2px; padding: 10px 10px 6px 16px; font-weight: 600; }
  .grow { flex: 1; }
  .filter { padding: 0 10px 4px; }
  .filter input {
    width: 100%; font-size: var(--smaller); padding: 4px 8px;
    background: var(--bg); border: 1px solid var(--line); border-radius: 6px;
  }
  .sort-bar {
    display: flex; align-items: center; gap: 4px; padding: 0 10px 6px 14px;
    color: var(--muted); font-size: var(--tiny);
  }
  .sort-label { flex-shrink: 0; }
  .sort-select {
    flex: 1; min-width: 0; border: 0; background: transparent; color: var(--muted);
    font-size: var(--tiny); padding: 2px 4px; border-radius: 5px; cursor: pointer;
  }
  .sort-select:hover { background: var(--hover); color: var(--fg); }
  .sort-dir { padding: 3px; flex-shrink: 0; }
  .sort-dir svg { width: 13px; height: 13px; transition: transform .12s; }
  .sort-dir.reversed svg { transform: rotate(180deg); }
  nav { flex: 1; overflow-y: auto; padding: 0 8px 12px; }
  .project + .project { margin-top: 6px; }
  .project-row { display: flex; align-items: center; gap: 2px; }
  .project-header {
    display: flex; align-items: center; gap: 5px; flex: 1; min-width: 0; text-align: left;
    border: 0; border-radius: 6px; padding: 4px 6px; color: var(--muted); font-size: var(--smaller); font-weight: 600;
  }
  .project-name { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .project-count { color: var(--faint); font-size: var(--tiny); font-weight: 400; flex-shrink: 0; }
  .project-pin, .project-add { opacity: 0; flex-shrink: 0; padding: 3px; }
  .project-pin svg, .project-add svg { width: 13px; height: 13px; }
  .project-pin.pinned { opacity: .65; }
  .project-row:hover .project-pin, .project-row:focus-within .project-pin,
  .project-row:hover .project-add, .project-row:focus-within .project-add { opacity: 1; }
  @media (hover: none) {
    .project-pin, .project-add { opacity: 1; }
  }
  .session-row { position: relative; display: flex; align-items: center; border-radius: 6px; }
  .session-row:hover { background: var(--hover); }
  .session-row.current { background: var(--hover); }
  .session-row.blocked,
  .session.agent.blocked,
  .project-header.blocked {
    background: color-mix(in srgb, var(--warning-dot, var(--warning)) 12%, transparent);
    box-shadow: inset 2px 0 0 var(--warning-dot, var(--warning));
  }
  .session-row.blocked:hover,
  .session-row.blocked.current {
    background: color-mix(in srgb, var(--warning-dot, var(--warning)) 18%, var(--hover));
  }
  .session-row.archived { opacity: .6; }
  .session-row .session { flex: 1; min-width: 0; background: transparent; }
  .session-row .session:hover { background: transparent; }
  .session {
    display: flex; align-items: center; gap: 7px; width: 100%; text-align: left;
    border: 0; border-radius: 6px; padding: 5px 8px;
  }
  .session.current { background: var(--hover); }
  .session-actions {
    display: none; align-items: center; gap: 1px; padding-right: 4px; flex-shrink: 0;
  }
  .session-row:hover .session-actions, .session-row:focus-within .session-actions { display: flex; }
  .session-row:hover .when, .session-row:focus-within .when,
  .session-row:hover .pin-mark, .session-row:focus-within .pin-mark { display: none; }
  .pin-mark { width: 9px; height: 9px; color: var(--muted); opacity: .65; flex-shrink: 0; }
  .row-action { padding: 3px; }
  .row-action svg { width: 13px; height: 13px; }
  .row-action.danger:hover { color: var(--error); }
  @media (hover: none) {
    .session-actions { display: flex; }
  }
  .confirm-row {
    display: flex; align-items: center; gap: 6px; padding: 5px 8px;
    border-radius: 6px; background: var(--soft); font-size: var(--tiny);
  }
  .confirm-text { flex: 1; color: var(--error); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .confirm-yes { border-color: var(--error); color: var(--error); padding: 1px 7px; font-size: var(--tiny); }
  .confirm-yes:hover { background: var(--removed-bg); }
  .confirm-no { border: 0; color: var(--muted); padding: 1px 6px; font-size: var(--tiny); }
  .archived-toggle {
    display: block; width: 100%; margin-top: 10px; text-align: left; border: 0; border-radius: 6px;
    padding: 5px 8px; color: var(--muted); font-size: var(--tiny);
  }
  .live { width: 7px; height: 7px; border-radius: 50%; background: var(--added); flex-shrink: 0; }
  .live.none { background: transparent; }
  .live.done { background: var(--added); }
  .live.working { background: var(--accent); animation: pulse 1.2s ease-in-out infinite; }
  .live.blocked {
    background: var(--warning-dot, var(--warning));
    box-shadow: 0 0 0 2px color-mix(in srgb, var(--warning-dot, var(--warning)) 32%, transparent);
    animation: pulse 1.2s ease-in-out infinite;
  }
  .live.error { background: var(--error); }
  .text { flex: 1; min-width: 0; }
  .name, .activity, .snippet, .where { display: block; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .name.untitled { color: var(--muted); }
  .session-row.unloaded .name { color: var(--muted); }
  .session-row.unloaded .name.untitled { color: var(--faint); }
  .session-row.unloaded .when { color: var(--faint); }
  .activity { color: var(--muted); font-size: var(--tiny); }
  .activity.error { color: var(--error); }
  .activity.blocked { color: var(--warning); font-weight: 500; }
  .snippet { color: var(--muted); font-size: var(--tiny); }
  .where { color: var(--faint); font: var(--tiny)/1.3 var(--mono); }
  .when { color: var(--muted); font-size: var(--tiny); flex-shrink: 0; }
  .twisty { display: inline-flex; align-items: center; justify-content: center; width: 14px; flex-shrink: 0; color: var(--muted); }
  .session.agent { color: var(--muted); }
  .session.agent.current { color: var(--fg); }
  .session.agent .live:not(.working, .blocked, .error, .done, .jobs) { background: var(--faint); }
  .finished-toggle {
    display: flex; align-items: center; gap: 4px; width: 100%; text-align: left;
    border: 0; border-radius: 6px; padding: 4px 8px 4px 20px; color: var(--muted); font-size: var(--tiny);
  }
  .more {
    display: block; width: 100%; text-align: left; border: 0; border-radius: 6px;
    padding: 4px 8px 4px 22px; color: var(--muted); font-size: var(--tiny);
  }
  .more.agent-more { padding-left: 38px; }
  .empty { padding: 12px 8px; color: var(--muted); font-size: var(--smaller); }
</style>
