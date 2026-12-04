<script lang="ts">
  import Block from "../Block.svelte";
  import { usePane } from "../context.ts";
  import { app } from "../state.svelte.ts";
  import { ticker } from "../time.svelte.ts";
  import { stateOf } from "./model.svelte.ts";
  import type { Group } from "./model.svelte.ts";
  import Stamp from "./Stamp.svelte";
  import ToolCall from "./ToolCall.svelte";

  // A running call shows on the row once it has run this long, so quick
  // calls do not flash past.
  const RUNNING_DELAY_MS = 200;

  let { group }: { group: Group } = $props();

  const pane = usePane();
  const states = $derived(group.calls.map((tool) => stateOf(pane.connection.jobs, tool)));
  const running = $derived(states.includes("running"));
  const failed = $derived(states.filter((state) => state === "failed").length);
  const clock = ticker(() => running, 100);

  const counts = $derived.by(() => {
    const counts = new Map<string, number>();
    for (const tool of group.calls) counts.set(tool.call.name, (counts.get(tool.call.name) ?? 0) + 1);
    return [...counts];
  });

  const current = $derived(
    group.calls.find((tool, index) =>
      states[index] === "running" && tool.time > 0 && clock.now - tool.time >= RUNNING_DELAY_MS),
  );
</script>

{#if app.options.tools === "coalesced"}
  <details class="group" bind:open={group.open}>
    <summary>
      <span class="mark {running ? 'running' : failed ? 'failed' : 'done'}">{running ? "●" : failed ? "✗" : "✓"}</span>
      <span>
        {#each counts as [name, calls], index (name)}{#if index > 0}{", "}{/if}<span class="name">{name}</span>{#if calls > 1}{` ×${calls}`}{/if}{/each}
        {#if failed}· <span class="error">{failed} failed</span>{/if}
      </span>
      <Stamp time={group.calls[0].time} />
      {#if current && !group.open}
        <span class="current"><span class="name">{current.call.name}</span> <Block block={current.call.summary} /></span>
      {/if}
    </summary>
    {#if group.open}
      <div class="calls">
        {#each group.calls as tool (tool)}<ToolCall {tool} />{/each}
      </div>
    {/if}
  </details>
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
