<script lang="ts">
  import { app } from "../state.svelte.ts";
  import { resolveIcon } from "../icons.ts";
  import { toolLabel } from "./group.ts";
  import type { Part } from "$protocol";
  import Block from "../Block.svelte";
  import Icon from "../Icon.svelte";
  import StatusMark, { type MarkState } from "../StatusMark.svelte";
  import { usePane } from "../context.ts";
  import { narrow } from "../sidebar/store.svelte.ts";
  import { workspace } from "../stream.ts";
  import { formatToolElapsed, ticker } from "../time.svelte.ts";
  import Body from "./Body.svelte";
  import { inputSource, jobOf, partsText, shownState, toolElapsedMs } from "./model.svelte.ts";
  import type { Tool } from "./model.svelte.ts";
  import Region from "./Region.svelte";
  import Self from "./ToolCall.svelte";
  import Stamp from "./Stamp.svelte";

  let { tool }: { tool: Tool } = $props();

  const pane = usePane();
  const mode = $derived(app.options.tool_presentation);
  const icon = $derived((mode === "compact" || mode === "both") && !!resolveIcon(tool.call.icon, app.options.icons));
  const name = $derived(toolLabel(mode, tool.call.name, icon));
  const job = $derived(jobOf(pane.connection.jobs, tool.call.id));
  const status = $derived(shownState(pane.connection.jobs, tool));
  const markState = $derived<MarkState>(
    status === "running" && job != null && !job.status ? "background" : status,
  );
  const clock = ticker(() => tool.held !== "hidden" && status === "running" && (tool.startedMs != null || job != null));

  const label = $derived.by(() => {
    if (!job) return "";
    if (!job.status) return "background";
    if (job.status === "exited") return job.code === 0 ? "completed" : job.code != null ? `exit ${job.code}` : "exited";
    if (job.status === "signal") return job.code != null ? `signal ${job.code}` : "killed";
    return job.status;
  });

  const elapsed = $derived.by(() => {
    const ms = toolElapsedMs(tool, job, status, clock.now);
    return ms != null ? formatToolElapsed(ms, status === "running") : "";
  });

  const summary = $derived(tool.held === "running" ? null : tool.summary);
  const output = $derived(
    tool.held === "running"
      ? []
      : job?.status && job.result.length > 0
        ? job.result
        : tool.body,
  );
  const hasOutput = $derived(!!tool.output || output.length > 0);
  const inputText = $derived(tool.open ? inputSource(tool.call.body) || tool.call.summary.text : "");
  const outputText = $derived(tool.open ? tool.output.replace(/\n+$/, "") || partsText(output) : "");
  const visibleChildren = $derived(tool.children.filter((child) => child.held !== "hidden"));
  const calls = $derived(visibleChildren.length);
  const spawned = $derived.by(() => {
    for (const agent of pane.connection.agents.values()) {
      if (agent.call_id === tool.call.id) return agent;
    }
    return null;
  });

  function openSpawned(event: MouseEvent) {
    if (!spawned) return;
    if (event.metaKey || event.ctrlKey) {
      workspace.newTab(spawned.id);
    } else if (event.altKey && !narrow.matches) {
      workspace.focus(pane.id);
      workspace.split("row", spawned.id);
    } else if (!workspace.focusAgent(spawned.id)) {
      workspace.show(pane, spawned.id);
    }
  }

  function lineCount(text: string, parts: Part[]) {
    return text && !parts.some((part) => part.bundle?.["text/x-diff"] != null) ? text.split("\n").length : 0;
  }

  function actionIcon(name: string): "stop" | "background" | null {
    if (name === "tool.stop") return "stop";
    if (name === "tool.background") return "background";
    return null;
  }
</script>

{#if tool.held !== "hidden"}
<div class="tool" data-call={tool.call.id}>
  <div class="row">
    <button
      type="button"
      class="toggle"
      class:running={status === "running"}
      title={tool.call.name}
      aria-expanded={tool.open}
      onclick={() => (tool.open = !tool.open)}
    >
      <StatusMark state={markState} />
      {#if icon}<Icon name={tool.call.icon} class="tool-icon" />{/if}
      {#if name}<span class="name">{name}</span>{/if}
      {#if tool.call.summary.text}<span class="call"><Block block={tool.call.summary} /></span>{/if}
      {#if (status === "running" || tool.streaming) && (tool.progressDisplay || tool.progress)}
        <span class="muted detail">{#if tool.progressDisplay}<Block block={tool.progressDisplay} />{:else}{tool.progress}{/if}</span>
      {:else if tool.streaming}
        <span class="muted detail">generating…</span>
      {:else if job && !job.status && (job.display.text || job.progress)}
        <span class="muted detail">{#if job.display.text}<Block block={job.display} />{:else}{job.progress}{/if} · {label}</span>
      {:else if label}
        <span class="muted detail">{label}</span>
      {:else if summary?.text && !job}
        <span class="muted detail"><Block block={summary} /></span>
      {/if}
      {#if elapsed}<span class="muted elapsed">{label || summary?.text ? `· ${elapsed}` : elapsed}</span>{/if}
      {#if calls > 0}<span class="muted">{calls} {calls === 1 ? "call" : "calls"}</span>{/if}
      <Icon name={tool.open ? "chevron-down" : "chevron-right"} class="chevron" />
    </button>
    <span class="actions">
      {#if spawned}
        <button
          type="button"
          class="icon-button row-action open-agent"
          title="Open child agent (Alt-click to split)"
          aria-label="Open child agent"
          onclick={openSpawned}
        >
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <path d="M14 4h6v6" />
            <path d="M10 14 20 4" />
            <path d="M19 14v5a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2h5" />
          </svg>
        </button>
      {/if}
      {#each tool.actions as action (action.name)}
        {@const icon = actionIcon(action.name)}
        <button
          type="button"
          class:icon-button={icon !== null}
          class:row-action={icon !== null}
          class:stop={icon === "stop"}
          title={action.description || action.label || action.name}
          aria-label={action.label || action.name}
          onclick={() => pane.runOnCall(action.name, tool.call.id)}
        >
          {#if icon === "stop"}
            <svg viewBox="0 0 24 24" aria-hidden="true">
              <rect x="5" y="5" width="14" height="14" rx="2.5" fill="currentColor" />
            </svg>
          {:else if icon === "background"}
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <rect x="3" y="3" width="11" height="11" rx="2" />
              <path d="M14 10h5a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2h-7a2 2 0 0 1-2-2v-5" />
            </svg>
          {:else}
            {action.label}
          {/if}
        </button>
      {/each}
      <Stamp time={tool.time} />
    </span>
  </div>
  {#if tool.open}
    <div class="body">
      <div class="card">
        {#if tool.call.body.length > 0 || !hasOutput}
          <Region kind="input" text={inputText} lines={lineCount(inputText, tool.call.body)} follow={tool.streaming} bind:full={tool.inputFull}>{#if tool.call.body.length > 0}<Body parts={tool.call.body} />{:else}<Block block={tool.call.summary} />{/if}</Region>
        {/if}
        {#if hasOutput}
          <Region kind="output" text={outputText} lines={lineCount(outputText, tool.output ? [] : output)} follow={status === "running"} failed={status === "failed"} bind:full={tool.outputFull}>{#if tool.output}{tool.output}{:else}<Body parts={output} />{/if}</Region>
        {/if}
      </div>
      {#if calls > 0}
        <div class="children">
          {#each visibleChildren as child (child)}<Self tool={child} />{/each}
        </div>
      {/if}
    </div>
  {/if}
</div>
{/if}

<style>
  .tool { font-size: var(--small); min-width: 0; }
  .row { display: flex; gap: 8px; align-items: center; }
  .toggle {
    border: 0;
    border-radius: 0;
    padding: 4px 0;
    color: var(--muted);
    text-align: left;
    display: flex;
    gap: 8px;
    align-items: center;
    min-width: 0;
  }
  .toggle:hover { background: none; }
  .toggle.running { color: var(--fg); }
  .toggle :global(.tool-icon) { width: 12px; height: 12px; flex-shrink: 0; }
  .name { font-weight: 600; flex-shrink: 0; }
  .call {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    min-width: 0;
  }
  .muted { color: var(--muted); font-size: var(--smaller); white-space: nowrap; flex-shrink: 0; }
  .detail { flex-shrink: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; }
  .elapsed { font-variant-numeric: tabular-nums; }
  .actions {
    margin-left: auto;
    display: flex;
    align-items: center;
    gap: 4px;
    flex-shrink: 0;
  }
  .actions :global(time) { margin-left: 4px; padding-left: 0; }
  .actions > button:not(.icon-button) { font-size: var(--smaller); padding: 0 7px; }
  .row-action { padding: 3px; }
  .row-action svg { width: 11px; height: 11px; }
  .row-action.stop:hover { color: var(--error); }
  .toggle[aria-expanded="true"] .call { white-space: normal; overflow-wrap: anywhere; }
  .body {
    margin-left: calc(1em + 8px);
    padding: 2px 0 6px;
    display: flex;
    flex-direction: column;
    gap: 6px;
  }
  .card { border: 1px solid var(--line); border-radius: 8px; overflow: clip; }
  .children { display: flex; flex-direction: column; gap: 4px; }
</style>
