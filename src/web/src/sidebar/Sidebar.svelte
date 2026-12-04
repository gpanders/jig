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

  function resize(event: PointerEvent) {
    const edge = event.currentTarget as HTMLElement;
    const left = edge.parentElement!.getBoundingClientRect().left;
    edge.setPointerCapture(event.pointerId);
    edge.classList.add("dragging");
    document.body.classList.add("resizing");
    const width = (x: number) => Math.round(Math.min(Math.max(x - left, 180), innerWidth * 0.6));
    edge.onpointermove = (move) => act().resize(width(move.clientX), false);
    edge.onpointerup = edge.onpointercancel = (end) => {
      edge.onpointermove = edge.onpointerup = edge.onpointercancel = null;
      edge.classList.remove("dragging");
      document.body.classList.remove("resizing");
      act().resize(width(end.clientX), true);
    };
  }
</script>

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
<div id="cwd">{sidebar.cwd}</div>
<label id="sessions-all"><input type="checkbox" bind:checked={sidebar.all} onchange={listSessions} /> All directories</label>
<nav id="session-list">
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
  id="sidebar-edge"
  role="separator"
  aria-orientation="vertical"
  title="Drag to resize. Double-click to reset."
  onpointerdown={resize}
  ondblclick={() => act().resize(250, true)}
></div>
