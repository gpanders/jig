<script lang="ts">
  import type { Agent, LiveStatus, SessionEntry } from "../protocol.ts";
  import { act, listSessions, narrow, rootId, sessionGroup, sessionWhen, sidebar } from "./store.svelte.ts";

  const titles: Record<string, string> = {
    working: "Working",
    idle: "Idle",
    blocked: "Waiting for you",
    error: "The last run failed",
  };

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

  function live(entry: SessionEntry): LiveStatus | null {
    return sidebar.live[entry.id] ?? (entry.live ? { state: entry.live, activity: entry.activity } : null);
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
      title="New session"
      aria-label="New session"
      onclick={() => {
        act().open("new");
        picked();
      }}
    >
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M12 5v14M5 12h14" /></svg>
    </button>
    <button class="icon-button" title="Hide sessions" aria-label="Hide sessions" onclick={() => act().show(false)}>
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"
        ><rect x="3" y="4" width="18" height="16" rx="2" /><path d="M9 4v16" /></svg
      >
    </button>
  </div>
  <div class="cwd">{sidebar.cwd}</div>
  <label class="all"><input type="checkbox" bind:checked={sidebar.all} onchange={listSessions} /> All directories</label>
  <nav>
    {#each sidebar.list as entry, index (entry.id)}
      {@const group = sessionGroup(entry.mtime_ms)}
      {@const current = entry.id === sidebar.current}
      {@const status = live(entry)}
      {#if index === 0 || group !== sessionGroup(sidebar.list[index - 1].mtime_ms)}
        <div class="session-group">{group}</div>
      {/if}
      <button
        type="button"
        class="session"
        class:current={current && !sidebar.viewing}
        title={entry.older_core ? `${entry.id} (held by an older jig)` : entry.id}
        onclick={() => choose(entry)}
      >
        <span class="live {status?.state ?? 'none'}" title={status ? titles[status.state] : undefined}></span>
        <span class="text">
          <span class="name" class:untitled={!entry.title && !entry.preview}>{entry.title || entry.preview || "Untitled"}</span>
          {#if status?.activity}
            <span class="activity" class:error={status.state === "error"}>{status.activity}</span>
          {/if}
          {#if sidebar.all && entry.cwd}<span class="where">{entry.cwd}</span>{/if}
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
        <span class="when">{sessionWhen(entry.mtime_ms)}</span>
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
  .brand { display: flex; align-items: center; padding: 10px 10px 4px 16px; font-weight: 600; }
  .grow { flex: 1; }
  .cwd { padding: 0 16px 8px; color: var(--muted); font: var(--tiny)/1.4 var(--mono); overflow-wrap: anywhere; }
  .all { display: flex; align-items: center; gap: 6px; padding: 0 16px 6px; color: var(--muted); font-size: var(--smaller); }
  nav { flex: 1; overflow-y: auto; padding: 0 8px 12px; }
  .session-group { color: var(--muted); font-size: var(--tiny); padding: 12px 8px 4px; }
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
  .where { color: var(--faint); font-size: var(--tiny); }
  .when { color: var(--muted); font-size: var(--tiny); flex-shrink: 0; }
  .twisty { width: 14px; flex-shrink: 0; color: var(--muted); text-align: center; transition: transform .1s; }
  .twisty.open { transform: rotate(90deg); }
  .session.agent { color: var(--muted); }
  .session.agent.current { color: var(--fg); }
  .session.agent .live:not(.working, .blocked, .error) { background: var(--faint); }
</style>
