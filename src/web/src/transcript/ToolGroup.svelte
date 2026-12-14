<script lang="ts">
  import { SvelteMap } from "svelte/reactivity";
  import Block from "../Block.svelte";
  import Icon from "../Icon.svelte";
  import { usePane } from "../context.ts";
  import { app } from "../state.svelte.ts";
  import { partitionToolGroup } from "./group.ts";
  import { shownState } from "./model.svelte.ts";
  import type { Group, Tool } from "./model.svelte.ts";
  import Stamp from "./Stamp.svelte";
  import ToolCall from "./ToolCall.svelte";

  let { group }: { group: Group } = $props();

  const pane = usePane();
  const segments = $derived(
    partitionToolGroup(group.calls, (tool) => shownState(pane.connection.jobs, tool) === "failed"),
  );
  const openOverrides = new SvelteMap<string, boolean>();

  $effect(() => {
    void group.open;
    openOverrides.clear();
  });

  function isOpen(key: string): boolean {
    return openOverrides.get(key) ?? group.open;
  }

  function setOpen(key: string, value: boolean) {
    if (segments.length === 1 && segments[0].kind === "group") {
      group.open = value;
      return;
    }
    openOverrides.set(key, value);
  }

  function countCalls(calls: Tool[]): { name: string; icon?: string | null; calls: number }[] {
    const counts = new Map<string, { name: string; icon?: string | null; calls: number }>();
    for (const tool of calls) {
      const existing = counts.get(tool.call.name);
      if (existing) {
        existing.calls += 1;
        if (!existing.icon && tool.call.icon) existing.icon = tool.call.icon;
      } else {
        counts.set(tool.call.name, { name: tool.call.name, icon: tool.call.icon, calls: 1 });
      }
    }
    return [...counts.values()];
  }

  function runningIn(calls: Tool[]): Tool | undefined {
    return calls.find((tool) => shownState(pane.connection.jobs, tool) === "running");
  }
</script>

{#if app.options.tools === "coalesced"}
  {#if segments.length > 0}
    <div class="flat">
      {#each segments as segment (segment.key)}
        {#if segment.kind === "single"}
          <ToolCall tool={segment.tool} />
        {:else}
          {@const counts = countCalls(segment.calls)}
          {@const segRunning = segment.calls.some((tool) => shownState(pane.connection.jobs, tool) === "running")}
          {@const current = runningIn(segment.calls)}
          {@const open = isOpen(segment.key)}
          <details
            class="group"
            {open}
            ontoggle={(event) => setOpen(segment.key, (event.currentTarget as HTMLDetailsElement).open)}
          >
            <summary>
              <span class="mark {segRunning ? 'running' : 'done'}">{segRunning ? "●" : "✓"}</span>
              <span class="group-names">
                {#each counts as entry, index (entry.name)}{#if index > 0}{", "}{/if}<span class="group-tool"><Icon name={entry.icon} class="tool-icon" /><span class="name">{entry.name}</span>{#if entry.calls > 1}{` ×${entry.calls}`}{/if}</span>{/each}
              </span>
              <Stamp time={segment.calls[0].time} />
              {#if current && !open}
                <span class="current"><Icon name={current.call.icon} class="tool-icon" /><span class="name">{current.call.name}</span> <Block block={current.call.summary} /></span>
              {/if}
            </summary>
            {#if open}
              <div class="calls">
                {#each segment.calls as tool (tool)}<ToolCall {tool} />{/each}
              </div>
            {/if}
          </details>
        {/if}
      {/each}
    </div>
  {/if}
{:else if group.calls.some((tool) => tool.held !== "hidden")}
  <div class="flat">
    {#each group.calls as tool (tool)}<ToolCall {tool} />{/each}
  </div>
{/if}

<style>
  .group {
    border: 1px solid var(--tool-border);
    background: var(--tool-bg);
    border-radius: 8px;
    font-size: var(--small);
  }
  .group :global(.tool) { background: transparent; }
  :global([data-theme="warm"]) .group :global(.tool) { border-color: var(--line); }
  summary {
    padding: 6px 11px;
    cursor: pointer;
    display: flex;
    flex-wrap: wrap;
    gap: 0 8px;
    align-items: baseline;
    list-style: none;
  }
  summary::-webkit-details-marker { display: none; }
  .name { font-weight: 600; }
  .group-tool {
    display: inline-flex;
    align-items: center;
    gap: 4px;
  }
  .group-tool :global(.tool-icon),
  .current :global(.tool-icon) {
    width: 13px;
    height: 13px;
    flex-shrink: 0;
    color: var(--muted);
    vertical-align: -2px;
  }
  .current :global(.tool-icon) {
    margin-right: 4px;
  }
  .current {
    flex-basis: 100%;
    padding-left: 20px;
    color: var(--muted);
    font: var(--smaller) var(--mono);
  }
  .calls { padding: 2px 11px 10px; display: flex; flex-direction: column; gap: 6px; }
  .flat { display: flex; flex-direction: column; gap: 8px; }
  :global([data-theme="warm"]) .flat > :global(.tool) { border-color: transparent; }
</style>
