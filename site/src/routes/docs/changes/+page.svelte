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
          {#if digest.headline}
            <span class="headline" title={digest.headline}>{digest.headline}</span>
          {/if}
        </li>
      {/each}
    </ul>
  {/if}
</article>

<style>
  .digests {
    display: grid;
    grid-template-columns: max-content max-content minmax(0, 1fr);
    gap: 0.6rem 0.75rem;
    padding: 0;
    list-style: none;
    line-height: 1.6;
  }

  .digests li {
    display: grid;
    grid-column: 1 / -1;
    grid-template-columns: subgrid;
    max-width: none;
  }

  .count,
  .headline {
    color: var(--muted);
  }

  .headline {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
</style>
