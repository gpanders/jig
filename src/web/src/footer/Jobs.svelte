<script lang="ts">
  import Icon from "../Icon.svelte";
  import StatusMark from "../StatusMark.svelte";
  import { usePane } from "../context.ts";
  import JobRows from "./JobRows.svelte";

  const pane = usePane();
  const running = $derived(pane.connection.runningJobs(pane.agent));
  let expanded = $state(false);
  $effect(() => {
    if (running.length <= 1) expanded = false;
  });
</script>

{#if running.length === 1}
  <div class="jobs single">
    <StatusMark state="background" />
    <JobRows {pane} jobs={running} />
  </div>
{:else if running.length > 1}
  <details class="jobs" bind:open={expanded}>
    <summary class="jobs-summary">
      <StatusMark state="background" />
      <span>{running.length} background jobs running</span>
      <Icon name={expanded ? "chevron-down" : "chevron-right"} class="chevron" />
    </summary>
    {#if expanded}
      <div class="job-list"><JobRows {pane} jobs={running} /></div>
    {/if}
  </details>
{/if}

<style>
  .jobs { display: flex; flex-direction: column; gap: 4px; padding: 6px 10px; border: 1px solid var(--line); border-radius: 8px; }
  .single { flex-direction: row; align-items: center; gap: 8px; }
  .single > :global(.job) { flex: 1; min-width: 0; }
  .jobs-summary {
    display: flex; align-items: center; gap: 8px; font-size: var(--small); cursor: pointer; list-style: none;
  }
  .jobs-summary::-webkit-details-marker { display: none; }
  .job-list { display: flex; flex-direction: column; gap: 4px; margin-top: 4px; padding-left: calc(1em + 8px); }
</style>
