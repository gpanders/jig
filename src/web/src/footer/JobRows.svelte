<script lang="ts">
  import Block from "../Block.svelte";
  import Icon from "../Icon.svelte";
  import { resolveIcon } from "../icons.ts";
  import type { Pane } from "../pane.svelte.ts";
  import { app } from "../state.svelte.ts";
  import type { Job } from "$protocol";
  import { formatElapsed, ticker } from "../time.svelte.ts";
  import { toolLabel } from "../transcript/group.ts";

  let { pane, jobs, opened }: {
    pane: Pane;
    jobs: Job[];
    /** Called when a job's call is opened in the transcript. */
    opened?: () => void;
  } = $props();

  const clock = ticker(() => true);

  // The transcript's calls are not reactive, so the check runs again on each tick.
  function openable(call: string, now: number) {
    return now > 0 && pane.feed.transcript.tools.has(call);
  }

  const maxIdWidth = $derived(Math.max(1, ...jobs.map((job) => short(job.id).length)) + 1);

  function short(id: string) {
    return id.slice(id.lastIndexOf("/") + 1);
  }
</script>

{#each jobs as job (job.id)}
  {@const line = job.summary.split("\n")[0]}
  {@const mode = app.options.tool_presentation}
  {@const icon = (mode === "compact" || mode === "both") && !!resolveIcon(job.icon, app.options.icons)}
  {@const name = toolLabel(mode, job.tool, icon)}
  <div class="job">
    <span class="muted job-id" style:min-width={`${maxIdWidth}ch`}>#{short(job.id)}</span>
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
          onclick={() => {
            opened?.();
            pane.feed.transcript.showTool(job.call_id, pane.element ?? document);
          }}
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
        onclick={() => pane.connection.request("job_stop", job.id)}
      >
        {#if resolveIcon("stop", app.options.icons)}
          <Icon name="stop" />
        {:else}
          ■
        {/if}
      </button>
    </span>
  </div>
{/each}

<style>
  .job { display: flex; align-items: center; gap: 8px; font-size: var(--small); }
  .job-id { font-variant-numeric: tabular-nums; flex-shrink: 0; }
  .job-tool { display: inline-flex; align-items: center; gap: 4px; flex-shrink: 0; }
  .job-tool :global(.tool-icon) { width: 14px; height: 14px; flex-shrink: 0; color: var(--muted); }
  .summary {
    flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
    color: var(--muted); font: var(--smaller) var(--mono);
  }
  .elapsed { color: var(--muted); font-variant-numeric: tabular-nums; }
  .job-actions { display: flex; align-items: center; gap: 4px; flex-shrink: 0; }
  .row-action.stop:hover { color: var(--error); }
  @media (max-width: 760px) {
    .job {
      display: grid; grid-template-columns: auto minmax(0, 1fr) auto auto; gap: 2px 8px;
      padding: 8px 0; border-bottom: 1px solid var(--line); font-size: var(--font);
    }
    .job:last-of-type { border-bottom: 0; }
    .summary { grid-column: 1 / 4; grid-row: 2; }
    .job-tool { grid-column: 2; }
    .elapsed { grid-column: 3; }
    .job-actions { grid-column: 4; grid-row: 1 / 3; }
    .row-action { display: grid; place-items: center; width: 44px; height: 44px; }
  }
</style>
