<script lang="ts">
  import { providePane } from "./context.ts";
  import Dialogs from "./dialog/Dialogs.svelte";
  import Footer from "./footer/Footer.svelte";
  import type { Tab } from "./layout.ts";
  import PaneHeader from "./PaneHeader.svelte";
  import type { Pane } from "./pane.svelte.ts";
  import { workspace } from "./stream.ts";
  import Transcript from "./transcript/Transcript.svelte";

  let { pane, tab, header }: { pane: Pane; tab: Tab; header: boolean } = $props();

  // The each blocks that show panes are keyed, so a component keeps its pane.
  // svelte-ignore state_referenced_locally
  providePane(pane);
</script>

<div
  class="pane"
  role="group"
  aria-label="Agent pane"
  bind:this={pane.element}
  onfocusin={() => workspace.focus(pane.id)}
  onpointerdown={() => workspace.focus(pane.id)}
>
  {#if header}<PaneHeader />{/if}
  <Transcript />
  <Dialogs {tab} />
  <Footer />
</div>

<style>
  .pane { flex: 1; min-width: 0; min-height: 0; display: flex; flex-direction: column; background: var(--bg); }
</style>
