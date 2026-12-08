<script lang="ts">
  import pages from "$pages";
  import facts from "$facts";
  import { resolve } from "$app/paths";
  import ModuleMap from "#lib/ModuleMap.svelte";
  import { moduleMap } from "#lib/map.ts";

  let { data } = $props();

  const marker = "<!-- module-map -->";
  const section = $derived(pages.sections[data.index]);
  const previous = $derived(pages.sections[data.index - 1]);
  const next = $derived(pages.sections[data.index + 1]);
  const parts = $derived(section.html.split(marker));
  const map = moduleMap(facts);
  const href = (slug: string) => resolve("/[slug]", { slug });
</script>

<svelte:head>
  <title>{section.title} · jig</title>
</svelte:head>

<div class="page">
  <nav>
    <ol>
      {#each pages.sections as s (s.slug)}
        <li class:current={s.slug === section.slug}>
          <a href={href(s.slug)} aria-current={s.slug === section.slug ? "page" : undefined}>{s.title}</a>
        </li>
      {/each}
    </ol>
  </nav>

  <article class="prose">
    {#each parts as part, i (i)}
      {@html part}
      {#if i < parts.length - 1}
        <div class="figure"><ModuleMap {map} /></div>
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

  nav {
    position: sticky;
    top: 1rem;
    font-size: 0.88rem;
  }

  nav ol {
    list-style: none;
    margin: 0;
    padding: 0;
  }

  nav li {
    padding: 0.2rem 0;
  }

  nav a {
    color: var(--muted);
  }

  nav .current a {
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
      grid-template-columns: 1fr;
    }

    nav {
      position: static;
    }
  }
</style>
