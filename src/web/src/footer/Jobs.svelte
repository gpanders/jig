<script lang="ts">
  import { request } from "../rpc.ts";
  import { app } from "../state.svelte.ts";
  import { formatElapsed, ticker } from "../time.svelte.ts";
  import * as transcript from "../transcript/transcript.ts";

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

<div id="jobs">
  {#each running as job (job.id)}
    {@const line = job.summary.split("\n")[0]}
    <div class="job-row">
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
