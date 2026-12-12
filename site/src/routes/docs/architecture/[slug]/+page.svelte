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
  import SidebarPage from "#lib/SidebarPage.svelte";
  import { guideGroups } from "#lib/nav.ts";
  import { moduleMap } from "#lib/map.ts";

  let { data } = $props();

  const section = $derived(pages.sections[data.index]);
  const previous = $derived(pages.sections[data.index - 1]);
  const next = $derived(pages.sections[data.index + 1]);
  const parts = $derived(section.html.split(/<!-- figure ([a-z-]+) -->/));
  const map = moduleMap(facts);
  const href = (slug: string) => resolve("/docs/architecture/[slug]", { slug });
</script>

<svelte:head>
  <title>{section.title} · jig</title>
</svelte:head>

<SidebarPage groups={guideGroups(section.slug)}>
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

    <footer class="pager">
      {#if previous}<a href={href(previous.slug)}>← {previous.title}</a>{:else}<a href={resolve("/docs/architecture")}
          >← Introduction</a
        >{/if}
      {#if next}<a href={href(next.slug)}>{next.title} →</a>{/if}
    </footer>
  </article>
</SidebarPage>

<style>
  .figure {
    margin: 1.5rem 0;
  }
</style>
