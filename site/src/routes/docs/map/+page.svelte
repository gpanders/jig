<script lang="ts">
  import SidebarPage from "#lib/SidebarPage.svelte";
  import { guideGroups } from "#lib/nav.ts";
  import facts from "$facts";
  import { resolve } from "$app/paths";
  import ModuleMap from "#lib/ModuleMap.svelte";
  import { moduleMap } from "#lib/map.ts";

  const map = moduleMap(facts);
</script>

<svelte:head>
  <title>Module map · jig</title>
</svelte:head>

<SidebarPage groups={guideGroups("map")}>
  <article class="prose">
    <h1>Module map</h1>
    <p>
      Each module is drawn one row above the highest module its layer may import. Select a module to see its imports,
      the modules that import it and its files. <a href={resolve("/docs/architecture/[slug]", { slug: "the-big-picture" })}>The big picture</a>
      explains the layers.
    </p>
  </article>

  <ModuleMap {map} />
</SidebarPage>

