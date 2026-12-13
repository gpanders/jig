<script lang="ts">
  import Block from "../Block.svelte";
  import { usePane } from "../context.ts";
  import { rootId } from "../ids.ts";
  import type { Job } from "../protocol.ts";
  import { formatElapsed, ticker } from "../time.svelte.ts";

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

  function short(id: string) {
    return id.slice(id.lastIndexOf("/") + 1);
  }
</script>

{#snippet jobRow(job: Job)}
  {@const line = job.summary.split("\n")[0]}
  <div class="job">
    <span class="mark running">●</span>
    <span class="muted">#{short(job.id)}</span>
    <span class="bold">{job.tool}</span>
    <span class="summary">
      {#if job.display.text}
        <Block block={job.display} />
      {:else}
        {line !== job.tool ? line : ""}{#if job.progress}{line !== job.tool && line ? " · " : ""}{job.progress}{/if}
      {/if}
    </span>
    <span class="elapsed">{formatElapsed(clock.now - job.started_ms)}</span>
    <span class="job-actions">
      {#if openable(job.call, clock.now)}
        <button
          type="button"
          class="icon-button row-action open-job"
          title="Open in transcript"
          aria-label="Open"
          onclick={() => pane.feed.transcript.showTool(job.call, pane.element ?? document)}
        >
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <path d="M14 4h6v6" />
            <path d="M10 14 20 4" />
            <path d="M19 14v5a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2h5" />
          </svg>
        </button>
      {/if}
      <button
        type="button"
        class="icon-button row-action stop"
        title="Stop"
        aria-label="Stop"
        onclick={() => connection.request("job_stop", { id: job.id })}
      >
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <rect x="5" y="5" width="14" height="14" rx="2.5" fill="currentColor" />
        </svg>
      </button>
    </span>
  </div>
{/snippet}

{#if running.length === 1}
  <div class="jobs">
    {@render jobRow(running[0])}
  </div>
{:else if running.length > 1}
  <details class="jobs" bind:open={expanded}>
    <summary class="jobs-summary">
      <span class="mark running">●</span>
      <span>{running.length} background jobs running</span>
      <span class="expander">{expanded ? "▾" : "▸"}</span>
    </summary>
    {#if expanded}
      <div class="job-list">
        {#each running as job (job.id)}
          {@render jobRow(job)}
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
  .job-list { display: flex; flex-direction: column; gap: 4px; margin-top: 4px; padding-left: 16px; }
  .job { display: flex; align-items: center; gap: 8px; font-size: var(--small); }
  .summary {
    flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
    color: var(--muted); font: var(--smaller) var(--mono);
  }
  .elapsed { color: var(--muted); font-variant-numeric: tabular-nums; }
  .job-actions { display: flex; align-items: center; gap: 4px; flex-shrink: 0; }
  .row-action { padding: 3px; }
  .row-action svg { width: 14px; height: 14px; }
  .row-action.stop:hover { color: var(--error); }
</style>
