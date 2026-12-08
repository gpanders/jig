<script lang="ts">
  import pages from "$pages";
  import { resolve } from "$app/paths";
</script>

<svelte:head>
  <title>{pages.intro.title}</title>
</svelte:head>

<article class="prose">
  {@html pages.intro.html}

  <h2>Contents</h2>
  <ol class="contents">
    {#each pages.sections as section (section.slug)}
      <li><a href={resolve("/[slug]", { slug: section.slug })}>{section.title.replace(/^\d+\.\s*/, "")}</a></li>
    {/each}
  </ol>

  <p><a href={resolve("/changes")}>Daily summaries of changes</a></p>
</article>

<style>
  .contents {
    font-size: 1.05rem;
    line-height: 1.9;
  }
</style>
