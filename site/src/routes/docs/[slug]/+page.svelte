<script lang="ts">
  import docs from "$docs";
  import { resolve } from "$app/paths";
  import SidebarPage from "#lib/SidebarPage.svelte";
  import { docsGroups } from "#lib/nav.ts";

  let { data } = $props();

  const page = $derived(docs.pages[data.index]);
  const previous = $derived(data.index === 0 ? { slug: "", title: "Overview" } : docs.pages[data.index - 1]);
  const next = $derived(docs.pages[data.index + 1]);
  const href = (slug: string) => (slug === "" ? resolve("/docs") : resolve("/docs/[slug]", { slug }));
</script>

<svelte:head>
  <title>{page.title} · jig</title>
</svelte:head>

<SidebarPage groups={docsGroups(page.slug)}>
  <article class="prose">
    {@html page.html}

    <footer class="pager">
      <a href={href(previous.slug)}>← {previous.title}</a>
      {#if next}<a href={href(next.slug)}>{next.title} →</a>{/if}
    </footer>
  </article>
</SidebarPage>
