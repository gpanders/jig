<script lang="ts">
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
  const visible = $derived(group.calls.some(tool => tool.held !== "hidden"));
  const segments = $derived(
    partitionToolGroup(
      group.calls,
      group.current && pane.feed.running,
    ),
  );

  function setOpen(calls: Tool[], open: boolean) {
    for (const tool of calls) {
      tool.groupOpen = open;
      if (!open) tool.open = false;
    }
  }
</script>

{#if app.options.tools === "coalesced"}
  {#if visible}
    <div class="flat">
      {#each segments as segment (segment.kind === "single" ? segment.tool : segment.calls[0])}
        {#if segment.kind === "single"}
          <ToolCall tool={segment.tool} />
        {:else}
          {@const failed = segment.calls.filter(tool => shownState(pane.connection.jobs, tool) === "failed").length}
          {@const running = segment.calls.filter(tool => shownState(pane.connection.jobs, tool) === "running").length}
          {@const open = segment.calls.some(tool => tool.groupOpen)}
          <details
            class="group"
            {open}
            ontoggle={(event) => {
              if (event.currentTarget.open !== open) setOpen(segment.calls, event.currentTarget.open);
            }}
          >
            <summary>
              <span>{segment.calls.length} tool calls{#if running} · <span class="running">{running} running in background</span>{/if}{#if failed} · <span class="failed">{failed} failed</span>{/if}</span>
              <Icon name={open ? "chevron-down" : "chevron-right"} class="chevron" />
              <Stamp time={segment.calls[0].time} />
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
{:else if visible}
  <div class="flat">
    {#each group.calls as tool (tool)}<ToolCall {tool} />{/each}
  </div>
{/if}

<style>
  .group { font-size: var(--small); }
  summary {
    color: var(--muted);
    padding: 4px 0;
    cursor: pointer;
    display: flex;
    gap: 6px;
    align-items: center;
    list-style: none;
  }
  summary::-webkit-details-marker { display: none; }
  .running { color: var(--accent); }
  .failed { color: var(--error); }
  .calls { margin-left: 16px; }
  .calls, .flat { display: flex; flex-direction: column; gap: 4px; }
</style>
