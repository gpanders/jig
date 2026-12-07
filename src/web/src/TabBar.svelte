<script lang="ts">
  import { workspace } from "./stream.ts";

  const tabs = $derived(workspace.layout.tabs.map((tab, index) => {
    const panes = workspace.panesOf(index);
    const focused = workspace.panes.get(tab.focused);
    const agent = focused?.agent ?? "";
    return {
      label: focused?.connection.title(agent) || focused?.connection.agents.get(agent)?.name || "Untitled",
      running: panes.some((pane) => pane.feed.running),
    };
  }));
</script>

{#if tabs.length > 1}
  <div class="tabs" role="tablist">
    {#each tabs as tab, index (index)}
      <div class="tab" class:current={index === workspace.layout.current}>
        <button
          role="tab"
          aria-selected={index === workspace.layout.current}
          onclick={() => workspace.selectTab(index)}
        >
          <span class="number">{index + 1}</span>
          <span class="label">{tab.label}</span>
          {#if tab.running}<span class="running" title="Running"></span>{/if}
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
  .tab button { border: 0; border-radius: 4px; padding: 4px 6px; display: flex; align-items: center; gap: 6px; white-space: nowrap; }
  .number { color: var(--faint); font-variant-numeric: tabular-nums; }
  .label { max-width: 20ch; overflow: hidden; text-overflow: ellipsis; }
  .running { width: 6px; height: 6px; border-radius: 50%; background: var(--accent); }
  .close { padding: 2px 6px; color: var(--muted); }
  .new-tab { padding: 3px; flex-shrink: 0; }
  .new-tab svg { width: 15px; height: 15px; }
</style>
