<script lang="ts">
  import { resolve } from "$app/paths";
  import { commitAt } from "#lib/links.ts";

  let { data } = $props();
</script>

<svelte:head>
  <title>Changes on {data.date} · jig</title>
</svelte:head>

<article class="prose">
  <p><a href={resolve("/changes")}>All changes</a></p>
  <h1>Changes on {data.date}</h1>

  {@html data.summary}

  <h2>Structure</h2>
  {#if data.structure.length === 0}
    <p>No changes to modules, imports or files.</p>
  {:else}
    <ul>
      {#each data.structure as line (line)}
        <li>{line}</li>
      {/each}
    </ul>
  {/if}

  <h2>Commits</h2>
  <ul>
    {#each data.commits as commit (commit.id)}
      <li><a href={commitAt(commit.id)}><code>{commit.id.slice(0, 8)}</code></a> {commit.subject}</li>
    {/each}
  </ul>
</article>
