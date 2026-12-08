<script lang="ts">
  import { usePane } from "./context.ts";
  import { agentState, stateLabel } from "./live.ts";
  import { workspace } from "./stream.ts";
  import { formatElapsed, ticker } from "./time.svelte.ts";

  const pane = usePane();
  const connection = $derived(pane.connection);
  const feed = $derived(pane.feed);
  const info = $derived(connection.agents.get(pane.agent));
  const title = $derived(connection.title(pane.agent));
  const started = $derived(feed.status?.run?.started_ms ?? null);
  const clock = ticker(() => started != null);
  const state = $derived(feed.status ? agentState(feed.status, connection.hasRunningJobs(pane.agent)) : "idle");
  const focused = $derived(workspace.focused === pane);
  const zoomed = $derived(workspace.tab?.zoomed ?? false);
</script>

<div class="header" class:focused>
  <span class="mark {state}" title={stateLabel(state)}></span>
  <span class="name">{info?.name ?? (pane.agent === connection.root ? "main" : pane.agent.split("/").pop())}</span>
  {#if title && title !== info?.name}<span class="title">{title}</span>{/if}
  <span class="state {state}">{stateLabel(state)}{#if started != null} · {formatElapsed(clock.now - started)}{/if}</span>
  <span class="grow"></span>
  <button class="icon-button" title="Split right" aria-label="Split right" onclick={() => workspace.split("row", pane.agent, pane.id)}>
    <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="3" y="4" width="14" height="12" rx="1.5" /><path d="M10 4v12" /></svg>
  </button>
  <button class="icon-button" title="Split down" aria-label="Split down" onclick={() => workspace.split("column", pane.agent, pane.id)}>
    <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="3" y="4" width="14" height="12" rx="1.5" /><path d="M3 10h14" /></svg>
  </button>
  <button
    class="icon-button"
    title={zoomed && focused ? "Unzoom" : "Zoom"}
    aria-label={zoomed && focused ? "Unzoom" : "Zoom"}
    onclick={() => {
      workspace.focus(pane.id);
      workspace.zoom();
    }}
  >
    <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round">
      {#if zoomed && focused}<path d="M8 3v5H3M12 3v5h5M8 17v-5H3M12 17v-5h5" />{:else}<path d="M3 8V3h5M17 8V3h-5M3 12v5h5M17 12v5h-5" />{/if}
    </svg>
  </button>
  <button class="icon-button" title="Close pane" aria-label="Close pane" onclick={() => workspace.close(pane.id)}>
    <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><path d="m5 5 10 10M15 5 5 15" /></svg>
  </button>
</div>

<style>
  .header {
    display: flex; align-items: center; gap: 8px; padding: 3px 8px 3px 12px; min-height: 30px;
    border-bottom: 1px solid var(--line); font-size: var(--smaller); color: var(--muted); background: var(--panel);
  }
  .header.focused { color: var(--fg); background: var(--soft); }
  .header > * { white-space: nowrap; }
  .name { font-weight: 600; }
  .title { overflow: hidden; text-overflow: ellipsis; min-width: 0; }
  .state { font-variant-numeric: tabular-nums; }
  .grow { flex: 1; }
  .icon-button svg { width: 15px; height: 15px; }
  .mark { width: 7px; height: 7px; border-radius: 50%; background: var(--faint); flex-shrink: 0; }
  .mark.running { background: var(--accent); }
  .mark.jobs { background: var(--added); }
  .mark.waiting {
    background: var(--warning-dot, var(--warning));
    box-shadow: 0 0 0 2px color-mix(in srgb, var(--warning-dot, var(--warning)) 30%, transparent);
    animation: pulse 1.2s ease-in-out infinite;
  }
  .mark.failed { background: var(--error); }
  .state.waiting { color: var(--warning); font-weight: 500; }
  .state.idle { color: var(--faint); }
</style>
