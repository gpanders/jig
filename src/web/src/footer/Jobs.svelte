<script lang="ts">
  import Block from "../Block.svelte";
  import Icon from "../Icon.svelte";
  import StatusMark from "../StatusMark.svelte";
  import { usePane } from "../context.ts";
  import { resolveIcon } from "../icons.ts";
  import { rootId } from "../ids.ts";
  import { app } from "../state.svelte.ts";
  import type { Job } from "$protocol";
  import { formatElapsed, ticker } from "../time.svelte.ts";
  import { toolLabel } from "../transcript/group.ts";

  const pane = usePane();
  const connection = $derived(pane.connection);
  const running = $derived([...connection.jobs.values()].filter((job) => !job.status && rootId(job.agent) === pane.agent));
  let expanded = $state(false);
  $effect(() => {
    if (running.length <= 1) expanded = false;
  });
  const clock = ticker(() => running.length === 1 || (running.length > 1 && expanded));

  // The transcript's calls are not reactive, so the check runs again on each tick.
  function openable(call: string, now: number) {
    return now > 0 && pane.feed.transcript.tools.has(call);
  }

  const maxIdWidth = $derived(Math.max(1, ...running.map((job) => short(job.id).length)) + 1);

  function short(id: string) {
    return id.slice(id.lastIndexOf("/") + 1);
  }
</script>

{#snippet jobRow(job: Job, showMark: boolean)}
  {@const line = job.summary.split("\n")[0]}
  {@const mode = app.options.tool_presentation}
  {@const icon = (mode === "compact" || mode === "both") && !!resolveIcon(job.icon, app.options.icons)}
  {@const name = toolLabel(mode, job.tool, icon)}
  <div class="job">
    {#if showMark}<StatusMark state="background" />{/if}
    <span class="muted job-id" style:min-width={showMark ? undefined : `${maxIdWidth}ch`}>#{short(job.id)}</span>
    {#if icon || name}
      <span class="job-tool" title={job.tool}>{#if icon}<Icon name={job.icon} class="tool-icon" />{/if}{#if name}<span class="bold">{name}</span>{/if}</span>
    {/if}
    <span class="summary">
      {#if job.display.text}
        <Block block={job.display} />
      {:else}
        {line !== job.tool ? line : ""}{#if job.progress}{line !== job.tool && line ? " · " : ""}{job.progress}{/if}
      {/if}
    </span>
    <span class="elapsed">{formatElapsed(clock.now - job.started_ms)}</span>
    <span class="job-actions">
      {#if openable(job.call_id, clock.now)}
        <button
          type="button"
          class="icon-button row-action open-job"
          title="Open in transcript"
          aria-label="Open"
          onclick={() => pane.feed.transcript.showTool(job.call_id, pane.element ?? document)}
        >
          {#if resolveIcon("open", app.options.icons)}
            <Icon name="open" />
          {:else}
            ↗
          {/if}
        </button>
      {/if}
      <button
        type="button"
        class="icon-button row-action stop"
        title="Stop"
        aria-label="Stop"
        onclick={() => connection.request("job_stop", job.id)}
      >
        {#if resolveIcon("stop", app.options.icons)}
          <Icon name="stop" />
        {:else}
          ■
        {/if}
      </button>
    </span>
  </div>
{/snippet}

{#if running.length === 1}
  <div class="jobs">
    {@render jobRow(running[0], true)}
  </div>
{:else if running.length > 1}
  <details class="jobs" bind:open={expanded}>
    <summary class="jobs-summary">
      <StatusMark state="background" />
      <span>{running.length} background jobs running</span>
      <span class="expander">{expanded ? "▾" : "▸"}</span>
    </summary>
    {#if expanded}
      <div class="job-list">
        {#each running as job (job.id)}
          {@render jobRow(job, false)}
        {/each}
      </div>
    {/if}
  </details>
{/if}

<style>
  .jobs { display: flex; flex-direction: column; gap: 4px; padding: 6px 10px; border: 1px solid var(--line); border-radius: 8px; }
  .jobs-summary {
    display: flex; align-items: center; gap: 8px; font-size: var(--small); cursor: pointer; list-style: none;
  }
  .jobs-summary::-webkit-details-marker { display: none; }
  .expander { color: var(--muted); }
  .job-list { display: flex; flex-direction: column; gap: 4px; margin-top: 4px; padding-left: calc(1em + 8px); }
  .job { display: flex; align-items: center; gap: 8px; font-size: var(--small); }
  .job-id { font-variant-numeric: tabular-nums; flex-shrink: 0; }
  .job-tool { display: inline-flex; align-items: center; gap: 4px; flex-shrink: 0; }
  .job-tool :global(.tool-icon) { width: 11px; height: 11px; flex-shrink: 0; color: var(--muted); }
  .summary {
    flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
    color: var(--muted); font: var(--smaller) var(--mono);
  }
  .elapsed { color: var(--muted); font-variant-numeric: tabular-nums; }
  .job-actions { display: flex; align-items: center; gap: 4px; flex-shrink: 0; }
  .row-action { padding: 3px; }
  .row-action :global(svg) { width: 11px; height: 11px; }
  .row-action.stop:hover { color: var(--error); }
</style>
