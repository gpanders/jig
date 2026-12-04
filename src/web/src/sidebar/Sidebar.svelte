<script lang="ts">
  import type { Agent, LiveState, SessionEntry } from "../protocol.ts";
  import {
    act,
    entryLive,
    groupLiveState,
    narrow,
    projectLabels,
    rootId,
    sessionCreatedMs,
    sessionProject,
    sessionWhen,
    setSortBy,
    sidebar,
    sortChoices,
    sortLabels,
    toggleProject,
    toggleSortReverse,
    workspaceLabel,
    type SortBy,
  } from "./store.svelte.ts";

  const MAX_PER_PROJECT = 5;

  const titles: Record<LiveState, string> = {
    working: "Working",
    idle: "Idle",
    blocked: "Waiting for you",
    error: "The last run failed",
  };

  interface ProjectGroup {
    project: string;
    label: string;
    entries: SessionEntry[];
    liveState: LiveState | null;
    newestId: string;
    newestMtime: number;
  }

  function cmpIdDesc(a: string, b: string): number {
    return a === b ? 0 : a > b ? -1 : 1;
  }

  function compareSessions(a: SessionEntry, b: SessionEntry): number {
    const dir = sidebar.sortReverse ? -1 : 1;
    if (sidebar.sortBy === "updated" && a.mtime_ms !== b.mtime_ms) {
      return (b.mtime_ms - a.mtime_ms) * dir;
    }
    return cmpIdDesc(a.id, b.id) * dir;
  }

  function compareGroups(a: ProjectGroup, b: ProjectGroup): number {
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

  const nested = $derived(sidebar.agents.some((agent) => agent.parent));

  // The current session's child agents, depth first.
  const agentRows = $derived.by(() => {
    const children = new Map<string, Agent[]>();
    for (const agent of sidebar.agents) {
      if (!agent.parent) continue;
      const parent = rootId(agent.parent);
      children.set(parent, [...(children.get(parent) ?? []), agent]);
    }
    const rows: { agent: Agent; depth: number }[] = [];
    const add = (parent: string, depth: number) => {
      for (const agent of children.get(parent) ?? []) {
        rows.push({ agent, depth });
        add(rootId(agent.id), depth + 1);
      }
    };
    add(sidebar.current, 1);
    return rows;
  });

  const filterWords = $derived(sidebar.filter.trim().toLowerCase().split(/\s+/).filter(Boolean));

  const groups = $derived.by((): ProjectGroup[] => {
    const byProject = new Map<string, SessionEntry[]>();
    for (const entry of sidebar.list) {
      const project = sessionProject(entry);
      byProject.set(project, [...(byProject.get(project) ?? []), entry]);
    }
    const labels = projectLabels(byProject.keys());
    const result: ProjectGroup[] = [];
    for (const [project, entries] of byProject) {
      const label = labels.get(project) ?? (project || "Other");
      const matched = filterWords.length === 0
        ? entries
        : entries.filter((entry) => {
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
        liveState: groupLiveState(matched, sidebar.live),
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
    const shown = group.entries.slice(0, MAX_PER_PROJECT);
    if (!shown.some((entry) => entry.id === sidebar.current)) {
      const active = group.entries.find((entry) => entry.id === sidebar.current);
      if (active) shown.push(active);
    }
    return { shown, hidden: group.entries.length - shown.length };
  }

  function picked() {
    if (narrow.matches) act().show(false);
  }

  function choose(entry: SessionEntry) {
    if (entry.older_core) {
      act().fail("cannot open session: it is held by an older jig");
      return;
    }
    if (entry.id === sidebar.current) act().view(null);
    else act().open(entry.id);
    picked();
  }

  function newIn(cwd?: string) {
    act().open("new", cwd);
    picked();
  }

  function toggleAgents(event: Event) {
    event.stopPropagation();
    sidebar.agentsOpen = !sidebar.agentsOpen;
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
  });

  let aside: HTMLElement;

  function outside(event: MouseEvent) {
    if (narrow.matches && !aside.contains(event.target as Node)) act().show(false);
  }
</script>

<svelte:document onclick={outside} />

<aside bind:this={aside}>
  <div class="brand">
    <span>jig</span><span class="grow"></span>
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
      placeholder="Filter projects or sessions"
      aria-label="Filter projects or sessions"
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
            aria-expanded={!collapsed}
            title={group.project || "Other"}
            onclick={() => toggleProject(group.project)}
          >
            <span class="twisty" class:open={!collapsed}>›</span>
            {#if collapsed && group.liveState}
              <span class="live {group.liveState}" title={titles[group.liveState]}></span>
            {/if}
            <span class="project-name">{group.label}</span>
            {#if collapsed}
              <span class="project-count">{group.entries.length}</span>
            {/if}
          </button>
          {#if group.project}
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
        </div>
        {#if !collapsed}
          {#each page.shown as entry (entry.id)}
            {@const current = entry.id === sidebar.current}
            {@const status = entryLive(entry, sidebar.live)}
            {@const ws = workspaceLabel(entry.cwd, group.project)}
            <button
              type="button"
              class="session"
              class:current={current && !sidebar.viewing}
              title={entry.older_core ? `${entry.id} (held by an older jig)` : entry.cwd || entry.id}
              onclick={() => choose(entry)}
            >
              <span class="live {status?.state ?? 'none'}" title={status ? titles[status.state] : undefined}></span>
              <span class="text">
                <span class="name" class:untitled={!entry.title && !entry.preview}
                  >{entry.title || entry.preview || "Untitled"}</span
                >
                {#if status?.activity}
                  <span class="activity" class:error={status.state === "error"}>{status.activity}</span>
                {/if}
                {#if ws}
                  <span class="where" title={entry.cwd}>{ws}</span>
                {/if}
              </span>
              {#if current && nested}
                <span
                  class="twisty"
                  class:open={sidebar.agentsOpen}
                  role="button"
                  tabindex="0"
                  title={sidebar.agentsOpen ? "Hide child agents" : "Show child agents"}
                  onclick={toggleAgents}
                  onkeydown={(event) => (event.key === "Enter" || event.key === " ") && toggleAgents(event)}>›</span
                >
              {/if}
              <span class="when">{sessionWhen(entryTimestamp(entry))}</span>
            </button>
            {#if current && nested && sidebar.agentsOpen}
              {#each agentRows as row (row.agent.id)}
                <button
                  type="button"
                  class="session agent"
                  class:current={row.agent.id === sidebar.viewing}
                  style:padding-left="{8 + 16 * row.depth}px"
                  title={row.agent.id}
                  onclick={() => {
                    act().view(row.agent.id);
                    picked();
                  }}
                >
                  <span class="live" title="Running"></span>
                  <span class="text"><span class="name">{row.agent.title || row.agent.name}</span></span>
                </button>
              {/each}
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
          {/if}
        {/if}
      </div>
    {:else}
      <div class="empty">{filterWords.length > 0 ? "No matching sessions" : "No sessions yet"}</div>
    {/each}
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
  .project-add { opacity: 0; flex-shrink: 0; padding: 3px; }
  .project-add svg { width: 14px; height: 14px; }
  .project-row:hover .project-add, .project-row:focus-within .project-add { opacity: 1; }
  @media (hover: none) {
    .project-add { opacity: 1; }
  }
  .session {
    display: flex; align-items: center; gap: 7px; width: 100%; text-align: left;
    border: 0; border-radius: 6px; padding: 5px 8px;
  }
  .session.current { background: var(--hover); }
  .live { width: 7px; height: 7px; border-radius: 50%; background: var(--added); flex-shrink: 0; }
  .live.none { background: transparent; }
  .live.working { background: var(--accent); animation: pulse 1.2s ease-in-out infinite; }
  .live.blocked { background: var(--warning); }
  .live.error { background: var(--error); }
  .text { flex: 1; min-width: 0; }
  .name, .activity, .where { display: block; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .name.untitled { color: var(--muted); }
  .activity { color: var(--muted); font-size: var(--tiny); }
  .activity.error { color: var(--error); }
  .where { color: var(--faint); font: var(--tiny)/1.3 var(--mono); }
  .when { color: var(--muted); font-size: var(--tiny); flex-shrink: 0; }
  .twisty { width: 14px; flex-shrink: 0; color: var(--muted); text-align: center; transition: transform .1s; }
  .twisty.open { transform: rotate(90deg); }
  .session.agent { color: var(--muted); }
  .session.agent.current { color: var(--fg); }
  .session.agent .live:not(.working, .blocked, .error) { background: var(--faint); }
  .more {
    display: block; width: 100%; text-align: left; border: 0; border-radius: 6px;
    padding: 4px 8px 4px 22px; color: var(--muted); font-size: var(--tiny);
  }
  .empty { padding: 12px 8px; color: var(--muted); font-size: var(--smaller); }
</style>
