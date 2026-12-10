<script lang="ts">
  import { workspace } from "./stream.ts";

  const tabs = $derived(workspace.layout.tabs.map((tab, index) => {
    const panes = workspace.panesOf(index);
    const focused = workspace.panes.get(tab.focused);
    const agent = focused?.agent ?? "";
    const blocked = panes.find((pane) => pane.connection.dialogs.length > 0)?.connection.dialogs[0].activity ?? null;
    const label = focused?.surface != null
      ? (focused.connection.surfaces.get(focused.surface)?.title || focused.surface)
      : (focused?.connection.title(agent) || focused?.connection.agents.get(agent)?.name || "Untitled");
    return {
      label,
      blocked,
      running: !blocked && panes.some((pane) => pane.feed?.running),
    };
  }));
</script>

{#if tabs.length > 1}
  <div class="tabs" role="tablist">
    {#each tabs as tab, index (index)}
      <div class="tab" class:current={index === workspace.layout.current} class:blocked={tab.blocked}>
        <button
          role="tab"
          aria-selected={index === workspace.layout.current}
          onclick={() => workspace.selectTab(index)}
        >
          <span class="number">{index + 1}</span>
          <span class="label">{tab.label}</span>
          {#if tab.blocked}
            <span class="blocked-dot" title={tab.blocked}></span>
          {:else if tab.running}
            <span class="running" title="Running"></span>
          {/if}
        </button>
        <button class="close" title="Close tab" aria-label={`Close tab ${index + 1}`} onclick={() => workspace.closeTab(index)}>×</button>
      </div>
    {/each}
    <button
      type="button"
      class="icon-button new-tab"
      title="New tab"
      aria-label="New tab"
      onclick={() => workspace.newTab()}
    >
      <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true">
        <path d="M10 4.5v11M4.5 10h11" />
      </svg>
    </button>
  </div>
{/if}

<style>
  .tabs { display: flex; align-items: center; gap: 2px; padding: 0 12px; border-bottom: 1px solid var(--line); font-size: var(--smaller); overflow-x: auto; }
  .tab { display: flex; align-items: center; border-bottom: 2px solid transparent; color: var(--muted); }
  .tab.current { border-bottom-color: var(--accent); color: var(--fg); }
  .tab.blocked { background: color-mix(in srgb, var(--warning-dot, var(--warning)) 14%, transparent); color: var(--fg); }
  .tab.blocked:not(.current) { border-bottom-color: var(--warning-dot, var(--warning)); }
  .tab button { border: 0; border-radius: 4px; padding: 4px 6px; display: flex; align-items: center; gap: 6px; white-space: nowrap; }
  .number { color: var(--faint); font-variant-numeric: tabular-nums; }
  .label { max-width: 20ch; overflow: hidden; text-overflow: ellipsis; }
  .running { width: 6px; height: 6px; border-radius: 50%; background: var(--accent); }
  .blocked-dot {
    width: 7px; height: 7px; border-radius: 50%; background: var(--warning-dot, var(--warning));
    box-shadow: 0 0 0 2px color-mix(in srgb, var(--warning-dot, var(--warning)) 32%, transparent);
    animation: pulse 1.2s ease-in-out infinite; flex-shrink: 0;
  }
  .close { padding: 2px 6px; color: var(--muted); }
  .new-tab { padding: 3px; flex-shrink: 0; }
  .new-tab svg { width: 15px; height: 15px; }
</style>
