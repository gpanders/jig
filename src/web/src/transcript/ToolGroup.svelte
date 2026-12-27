<script lang="ts">
  import Icon from "../Icon.svelte";
  import { usePane } from "../context.ts";
  import { app } from "../state.svelte.ts";
  import { partitionToolGroup } from "./group.ts";
  import { shownState } from "./model.svelte.ts";
  import type { Group, Tool } from "./model.svelte.ts";
  import { shows } from "./shown.ts";
  import Stamp from "./Stamp.svelte";
  import ToolCall from "./ToolCall.svelte";

  let { group }: { group: Group } = $props();

  const pane = usePane();
  const visible = $derived(group.calls.some(tool => tool.held !== "hidden"));
  const segments = $derived(
    partitionToolGroup(
      group.calls,
      group.current && pane.feed.running,
      app.options.tool_group_min,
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
    <div class="flat" use:shows={group}>
      {#each segments as segment (segment.kind === "single" ? segment.tool : segment.calls[0])}
        {#if segment.kind === "single"}
          <ToolCall tool={segment.tool} />
        {:else}
          {@const failed = segment.calls.filter(tool => shownState(pane.connection.jobs, tool) === "failed").length}
          {@const running = segment.calls.filter(tool => shownState(pane.connection.jobs, tool) === "running").length}
          {@const open = segment.calls.some(tool => tool.groupOpen)}
          <div class="group">
            <div class="row">
              <button type="button" class="toggle" aria-expanded={open} onclick={() => setOpen(segment.calls, !open)}>
                <span>{segment.calls.length} tool calls{#if running}{" · "}<span class="running">{running} running in background</span>{/if}{#if failed}{" · "}<span class="failed">{failed} failed</span>{/if}</span>
                <Icon name={open ? "chevron-down" : "chevron-right"} class="chevron" />
              </button>
              <Stamp time={segment.calls[0].time} />
            </div>
            {#if open}
              <div class="calls">
                {#each segment.calls as tool (tool)}<ToolCall {tool} />{/each}
              </div>
            {/if}
          </div>
        {/if}
      {/each}
    </div>
  {/if}
{:else if visible}
  <div class="flat" use:shows={group}>
    {#each group.calls as tool (tool)}<ToolCall {tool} />{/each}
  </div>
{/if}

<style>
  .group { font-size: var(--small); }
  .row { display: flex; align-items: center; }
  .toggle {
    border: 0;
    border-radius: 0;
    padding: 2px 0;
    color: var(--muted);
    text-align: left;
    display: flex;
    gap: 6px;
    align-items: center;
    min-width: 0;
  }
  .toggle:hover { background: none; }
  .running { color: var(--accent); }
  .failed { color: var(--error); }
  .calls { margin-left: 16px; }
  .calls, .flat { display: flex; flex-direction: column; gap: 2px; }
</style>
