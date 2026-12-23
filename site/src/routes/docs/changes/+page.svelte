<script lang="ts">
  import { resolve } from "$app/paths";

  let { data } = $props();
</script>

<svelte:head>
  <title>Changes · jig</title>
</svelte:head>

<article class="prose">
  <h1>Changes</h1>
  <p>Each day with new commits on master has a summary of the changes.</p>
  {#if data.digests.length === 0}
    <p>No summaries yet.</p>
  {:else}
    <ul class="digests">
      {#each data.digests as digest (digest.date)}
        <li>
          <a href={resolve("/docs/changes/[date]", { date: digest.date })}>{digest.date}</a>
          <span class="count">{digest.commits} {digest.commits === 1 ? "commit" : "commits"}</span>
          {#if digest.summary}
            <span class="summary">{digest.summary}</span>
          {/if}
        </li>
      {/each}
    </ul>
  {/if}
</article>

<style>
  .digests {
    list-style: none;
    padding: 0;
    line-height: 1.6;
  }

  .digests li {
    margin-bottom: 0.6rem;
  }

  .count,
  .summary {
    color: var(--muted);
    margin-left: 0.75rem;
  }

  @media (max-width: 600px) {
    .summary {
      display: block;
      margin-left: 0;
    }
  }
</style>
