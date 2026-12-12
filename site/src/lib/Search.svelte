<script lang="ts" module>
  import type { SearchSection } from "./search.ts";

  let index: Promise<SearchSection[]> | undefined;
</script>

<script lang="ts">
  import { goto } from "$app/navigation";
  import { resolve } from "$app/paths";
  import { search } from "./search.ts";

  let { onopen }: { onopen?: () => void } = $props();
  let query = $state("");
  let sections: SearchSection[] = $state([]);
  let status: "idle" | "loading" | "ready" | "error" = $state("idle");
  const hits = $derived(search(sections, query).slice(0, 8));

  function load() {
    if (status === "ready" || status === "loading") return;
    status = "loading";
    const pending = (index ??= (async () => {
      const url = new URL(resolve("/docs/search.json"), location.href);
      const response = await fetch(url);
      if (!response.ok) throw new Error(`search index HTTP ${response.status}`);
      const loaded: SearchSection[] = await response.json();
      return loaded.map((section) => {
        const href = new URL(section.href, url);
        return { ...section, href: href.pathname + href.hash };
      });
    })());
    pending.then(
      (loaded) => {
        sections = loaded;
        status = "ready";
      },
      () => {
        if (index === pending) index = undefined;
        status = "error";
      },
    );
  }

  function open(href: string) {
    query = "";
    onopen?.();
    goto(href);
  }

  function follow(event: MouseEvent) {
    if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    query = "";
    onopen?.();
  }

  function key(event: KeyboardEvent) {
    if (event.isComposing) return;
    if (event.key === "Enter" && hits[0]) open(hits[0].section.href);
    if (event.key === "Escape") query = "";
  }
</script>

<div class="search">
  <input
    type="search"
    placeholder="Search"
    aria-label="Search the docs and the guide"
    bind:value={query}
    onfocus={load}
    oninput={load}
    onkeydown={key}
  />
  {#if query.trim()}
    <ol class="hits">
      {#if status === "loading"}
        <li class="none">Loading…</li>
      {:else if status === "error"}
        <li class="none">Search is unavailable right now.</li>
      {:else}
        {#each hits as hit (hit.section.href)}
          <li>
            <a href={hit.section.href} onclick={follow}>
              <span class="where">{hit.section.group} › {hit.section.page}{hit.section.heading === hit.section.page ? "" : ` › ${hit.section.heading}`}</span>
              <span class="excerpt">{hit.excerpt}</span>
            </a>
          </li>
        {:else}
          <li class="none">No section holds every word.</li>
        {/each}
      {/if}
    </ol>
  {/if}
</div>

<style>
  .search { margin-bottom: 1rem; }
  input {
    width: 100%; box-sizing: border-box; padding: 0.35rem 0.6rem; font: inherit;
    border: 1px solid var(--line); border-radius: 6px; background: transparent; color: inherit;
  }
  .hits { list-style: none; margin: 0.4rem 0 0; padding: 0; }
  .hits a { display: block; padding: 0.35rem 0.2rem; text-decoration: none; color: inherit; border-radius: 4px; }
  .hits a:hover, .hits a:focus-visible { color: var(--fg); background: color-mix(in srgb, var(--line) 50%, transparent); }
  .where { display: block; font-weight: 600; overflow-wrap: anywhere; }
  .excerpt { display: block; color: var(--muted); font-size: 0.85em; overflow-wrap: anywhere; }
  .none { color: var(--muted); padding: 0.35rem 0.2rem; }
</style>
