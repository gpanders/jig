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
          <a href={resolve("/changes/[date]", { date: digest.date })}>{digest.date}</a>
          <span class="count">{digest.commits} {digest.commits === 1 ? "commit" : "commits"}</span>
          <span class="subject">{digest.subject}</span>
        </li>
      {/each}
    </ul>
  {/if}
</article>

<style>
  .digests {
    list-style: none;
    padding: 0;
    line-height: 2;
  }

  .count,
  .subject {
    color: var(--muted);
    margin-left: 0.75rem;
  }
</style>
