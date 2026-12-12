<script lang="ts">
  import pages from "$pages";
  import { resolve } from "$app/paths";
  import SidebarPage from "#lib/SidebarPage.svelte";
  import { guideGroups } from "#lib/nav.ts";
</script>

<svelte:head>
  <title>{pages.intro.title}</title>
</svelte:head>

<SidebarPage groups={guideGroups("")}>
  <article class="prose">
    {@html pages.intro.html}

    <h2>Contents</h2>
    <ol class="contents">
      {#each pages.sections as section (section.slug)}
        <li>
          <a href={resolve("/docs/architecture/[slug]", { slug: section.slug })}>{section.title.replace(/^\d+\.\s*/, "")}</a>
        </li>
      {/each}
    </ol>
  </article>
</SidebarPage>

<style>
  .contents {
    font-size: 1.05rem;
    line-height: 1.9;
  }
</style>
