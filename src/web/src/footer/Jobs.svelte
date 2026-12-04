<script lang="ts">
  import { request } from "../rpc.ts";
  import { app } from "../state.svelte.ts";
  import { formatElapsed, ticker } from "../time.svelte.ts";
  import * as transcript from "../transcript/model.svelte.ts";

  const running = $derived([...app.jobs.values()].filter((job) => !job.status));
  const clock = ticker(() => running.length > 0);

  // The transcript's calls are not reactive, so the check runs again on each tick.
  function openable(call: string, now: number) {
    return now > 0 && transcript.hasTool(call);
  }

  function short(id: string) {
    return id.slice(id.lastIndexOf("/") + 1);
  }
</script>

{#if running.length > 0}
  <div class="jobs">
    {#each running as job (job.id)}
      {@const line = job.summary.split("\n")[0]}
      <div class="job">
        <span class="mark running">●</span>
        <span class="muted">#{short(job.id)}</span>
        {#if app.session?.id && job.agent && job.agent !== app.session.id}
          <span class="muted">agent {short(job.agent)} ·</span>
        {/if}
        <span class="bold">{job.tool}</span>
        <span class="summary">{line !== job.tool ? line : ""}</span>
        <span class="elapsed">{formatElapsed(clock.now - job.started_ms)}</span>
        {#if openable(job.call, clock.now)}
          <button onclick={() => transcript.showTool(job.call)}>Open</button>
        {/if}
        <button onclick={() => request("stop_job", { id: job.id })}>Stop</button>
      </div>
    {/each}
  </div>
{/if}

<style>
  .jobs { display: flex; flex-direction: column; gap: 4px; padding: 6px 10px; border: 1px solid var(--line); border-radius: 8px; }
  .job { display: flex; align-items: center; gap: 8px; font-size: var(--small); }
  .summary {
    flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
    color: var(--muted); font: var(--smaller) var(--mono);
  }
  .elapsed { color: var(--muted); font-variant-numeric: tabular-nums; }
  button { font-size: var(--smaller); padding: 0 7px; }
</style>
