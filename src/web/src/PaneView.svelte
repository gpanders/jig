<script lang="ts">
  import { providePane } from "./context.ts";
  import Footer from "./footer/Footer.svelte";
  import { layout } from "./layout.svelte.ts";
  import type { Pane } from "./pane.svelte.ts";
  import Transcript from "./transcript/Transcript.svelte";

  let { pane }: { pane: Pane } = $props();

  // The each block that shows panes is keyed, so a component keeps its pane.
  // svelte-ignore state_referenced_locally
  providePane(pane);
</script>

<div class="pane" role="group" bind:this={pane.element} onfocusin={() => (layout.focused = pane)} onpointerdown={() => (layout.focused = pane)}>
  <Transcript />
  <Footer />
</div>

<style>
  .pane { flex: 1; min-width: 0; min-height: 0; display: flex; flex-direction: column; }
</style>
