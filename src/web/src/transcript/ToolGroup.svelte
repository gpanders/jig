<script lang="ts">
  import { SvelteMap } from "svelte/reactivity";
  import Block from "../Block.svelte";
  import { usePane } from "../context.ts";
  import { app } from "../state.svelte.ts";
  import { ticker } from "../time.svelte.ts";
  import { partitionToolGroup } from "./group.ts";
  import { stateOf } from "./model.svelte.ts";
  import type { Group, Tool } from "./model.svelte.ts";
  import Stamp from "./Stamp.svelte";
  import ToolCall from "./ToolCall.svelte";

  const RUNNING_DELAY_MS = 200;

  let { group }: { group: Group } = $props();

  const pane = usePane();
  const segments = $derived(
    partitionToolGroup(group.calls, (tool) => stateOf(pane.connection.jobs, tool) === "failed"),
  );
  const running = $derived(group.calls.some((tool) => stateOf(pane.connection.jobs, tool) === "running"));
  const clock = ticker(() => running, 100);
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

  function countCalls(calls: Tool[]): [string, number][] {
    const counts = new Map<string, number>();
    for (const tool of calls) counts.set(tool.call.name, (counts.get(tool.call.name) ?? 0) + 1);
    return [...counts];
  }

  function runningIn(calls: Tool[]): Tool | undefined {
    return calls.find(
      (tool) => stateOf(pane.connection.jobs, tool) === "running" && tool.time > 0 && clock.now - tool.time >= RUNNING_DELAY_MS,
    );
  }
</script>

{#if app.options.tools === "coalesced"}
  <div class="flat">
    {#each segments as segment (segment.key)}
      {#if segment.kind === "single"}
        <ToolCall tool={segment.tool} />
      {:else}
        {@const counts = countCalls(segment.calls)}
        {@const segRunning = segment.calls.some((tool) => stateOf(pane.connection.jobs, tool) === "running")}
        {@const current = runningIn(segment.calls)}
        {@const open = isOpen(segment.key)}
        <details
          class="group"
          {open}
          ontoggle={(event) => setOpen(segment.key, (event.currentTarget as HTMLDetailsElement).open)}
        >
          <summary>
            <span class="mark {segRunning ? 'running' : 'done'}">{segRunning ? "●" : "✓"}</span>
            <span>
              {#each counts as [name, calls], index (name)}{#if index > 0}{", "}{/if}<span class="name">{name}</span>{#if calls > 1}{` ×${calls}`}{/if}{/each}
            </span>
            <Stamp time={segment.calls[0].time} />
            {#if current && !open}
              <span class="current"><span class="name">{current.call.name}</span> <Block block={current.call.summary} /></span>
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
{:else}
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
