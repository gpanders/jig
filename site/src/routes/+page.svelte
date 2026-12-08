<script lang="ts">
  import facts from "$facts";
  import ModuleMap from "#lib/ModuleMap.svelte";
  import { moduleMap } from "#lib/map.ts";

  const map = moduleMap(facts);
</script>

<svelte:head>
  <title>jig architecture</title>
</svelte:head>

<h1>Modules</h1>
<p class="lead">
  jig's source is split into {map.modules.length} modules in layers. A module may import only the modules below it that
  its layer allows. Select a module to see its files and its imports.
</p>

<ModuleMap {map} />

<style>
  h1 {
    font-size: 1.6rem;
    letter-spacing: -0.02em;
    margin: 1rem 0 0.25rem;
  }

  .lead {
    color: var(--muted);
    max-width: 46rem;
    margin: 0 0 1.5rem;
  }
</style>
