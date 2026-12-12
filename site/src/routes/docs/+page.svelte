<script lang="ts">
  import docs from "$docs";
  import { resolve } from "$app/paths";
  import SidebarPage from "#lib/SidebarPage.svelte";
  import { docsGroups } from "#lib/nav.ts";
</script>

<svelte:head>
  <title>{docs.intro.title}</title>
</svelte:head>

<SidebarPage groups={docsGroups("")}>
  <article class="prose">
    {@html docs.intro.html}

    <h2>How jig works</h2>
    <p>
      The <a href={resolve("/docs/architecture")}>architecture guide</a> explains jig's design for people who want to change
      it or understand how it works.
    </p>

    <footer class="pager">
      <span></span>
      {#if docs.pages[0]}
        <a href={resolve("/docs/[slug]", { slug: docs.pages[0].slug })}>{docs.pages[0].title} →</a>
      {/if}
    </footer>
  </article>
</SidebarPage>
