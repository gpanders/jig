<script lang="ts">
  import pages from "$pages";
  import facts from "$facts";
  import { resolve } from "$app/paths";
  import ModuleMap from "#lib/ModuleMap.svelte";
  import ProtocolExplorer from "#lib/ProtocolExplorer.svelte";
  import JournalCrash from "#lib/JournalCrash.svelte";
  import TurnFigure from "#lib/TurnFigure.svelte";
  import OutboxFigure from "#lib/OutboxFigure.svelte";
  import AgentTree from "#lib/AgentTree.svelte";
  import { moduleMap } from "#lib/map.ts";

  let { data } = $props();

  const section = $derived(pages.sections[data.index]);
  const previous = $derived(pages.sections[data.index - 1]);
  const next = $derived(pages.sections[data.index + 1]);
  const parts = $derived(section.html.split(/<!-- figure ([a-z-]+) -->/));
  const map = moduleMap(facts);
  const href = (slug: string) => resolve("/[slug]", { slug });
</script>

<svelte:head>
  <title>{section.title} · jig</title>
</svelte:head>

<div class="page">
  {#snippet contents()}
    <ol>
      {#each pages.sections as s (s.slug)}
        <li class:current={s.slug === section.slug}>
          <a href={href(s.slug)} aria-current={s.slug === section.slug ? "page" : undefined}>{s.title}</a>
        </li>
      {/each}
    </ol>
  {/snippet}

  <nav class="side">{@render contents()}</nav>
  <details class="toc">
    <summary>Contents</summary>
    {@render contents()}
  </details>

  <article class="prose">
    {#each parts as part, i (i)}
      {#if i % 2 === 0}
        {@html part}
      {:else if part === "module-map"}
        <div class="figure"><ModuleMap {map} /></div>
      {:else if part === "protocol"}
        <div class="figure"><ProtocolExplorer inline /></div>
      {:else if part === "turn"}
        <div class="figure"><TurnFigure /></div>
      {:else if part === "outbox"}
        <div class="figure"><OutboxFigure /></div>
      {:else if part === "journal-crash"}
        <div class="figure"><JournalCrash /></div>
      {:else if part === "agent-tree"}
        <div class="figure"><AgentTree /></div>
      {/if}
    {/each}

    <footer>
      {#if previous}<a href={href(previous.slug)}>← {previous.title}</a>{:else}<span></span>{/if}
      {#if next}<a href={href(next.slug)}>{next.title} →</a>{/if}
    </footer>
  </article>
</div>

<style>
  .page {
    display: grid;
    grid-template-columns: 15rem minmax(0, 1fr);
    gap: 2.5rem;
    align-items: start;
  }

  .side {
    position: sticky;
    top: 1rem;
    font-size: 0.88rem;
  }

  .toc {
    display: none;
    font-size: 0.95rem;
    border-bottom: 1px solid var(--line);
    padding-bottom: 0.5rem;
  }

  .toc summary {
    cursor: pointer;
    color: var(--muted);
  }

  .toc ol {
    margin-top: 0.5rem;
  }

  ol {
    list-style: none;
    margin: 0;
    padding: 0;
  }

  li {
    padding: 0.2rem 0;
  }

  li a {
    color: var(--muted);
  }

  .current a {
    color: var(--fg);
    font-weight: 600;
  }

  .figure {
    margin: 1.5rem 0;
  }

  footer {
    display: flex;
    justify-content: space-between;
    gap: 1rem;
    margin-top: 3rem;
    padding-top: 1rem;
    border-top: 1px solid var(--line);
  }

  @media (max-width: 900px) {
    .page {
      grid-template-columns: minmax(0, 1fr);
      gap: 1rem;
    }

    .side {
      display: none;
    }

    .toc {
      display: block;
    }
  }
</style>
