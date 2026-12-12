<script lang="ts" module>
  import type { Heading } from "./pages.ts";

  /** A link in the sidebar. The current page lists its headings under it. */
  export type Item = { href: string; title: string; current?: boolean; headings?: Heading[] };

  /** A titled group of sidebar links. */
  export type Group = { label?: string; items: Item[] };
</script>

<script lang="ts">
  import { afterNavigate } from "$app/navigation";
  import type { Snippet } from "svelte";
  import Search from "./Search.svelte";

  let { groups, children }: { groups: Group[]; children: Snippet } = $props();
  let tocOpen = $state(false);

  afterNavigate(() => {
    tocOpen = false;
  });

  function closeToc() {
    tocOpen = false;
  }
</script>

<div class="page">
  {#snippet contents()}
    <Search onopen={closeToc} />
    {#each groups as group, g (g)}
      {#if group.label}<p class="label">{group.label}</p>{/if}
      <ol>
        {#each group.items as item (item.href)}
          <li class:current={item.current}>
            <a href={item.href} aria-current={item.current ? "page" : undefined} onclick={closeToc}>{item.title}</a>
            {#if item.current && item.headings?.length}
              <ol class="headings">
                {#each item.headings as heading (heading.id)}
                  <li><a href="#{heading.id}" onclick={closeToc}>{heading.text}</a></li>
                {/each}
              </ol>
            {/if}
          </li>
        {/each}
      </ol>
    {/each}
  {/snippet}

  <nav class="side" aria-label="Pages">{@render contents()}</nav>
  <details class="toc" bind:open={tocOpen}>
    <summary>Contents</summary>
    <nav aria-label="Pages">{@render contents()}</nav>
  </details>

  <div class="body">{@render children()}</div>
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
    max-height: calc(100vh - 2rem);
    overflow-y: auto;
    font-size: 0.88rem;
  }

  .label {
    margin: 1.25rem 0 0.4rem;
    color: var(--muted);
    font-size: 0.75rem;
    font-weight: 600;
    letter-spacing: 0.06em;
    text-transform: uppercase;
  }

  .label:first-child {
    margin-top: 0;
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

  .toc .label:first-of-type,
  .toc ol:first-of-type {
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

  .current > a {
    color: var(--fg);
    font-weight: 600;
  }

  .headings {
    margin: 0.3rem 0 0.2rem 0.75rem;
    padding-left: 0.6rem;
    border-left: 1px solid var(--line);
  }

  .headings li {
    padding: 0.15rem 0;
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
