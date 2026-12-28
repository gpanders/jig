<script lang="ts">
  import { providePane } from "./context.ts";
  import Dialogs from "./dialog/Dialogs.svelte";
  import Footer from "./footer/Footer.svelte";
  import type { Tab } from "./layout.ts";
  import { listen } from "./listen.ts";
  import PaneHeader from "./PaneHeader.svelte";
  import type { Pane } from "./pane.svelte.ts";
  import { workspace } from "./stream.ts";
  import { search } from "./search.svelte.ts";
  import Search from "./Search.svelte";
  import SurfaceView from "./SurfaceView.svelte";
  import Toast from "./Toast.svelte";
  import Transcript from "./transcript/Transcript.svelte";

  let { pane, tab, header }: { pane: Pane; tab: Tab; header: boolean } = $props();

  // The each blocks that show panes are keyed, so a component keeps its pane.
  // svelte-ignore state_referenced_locally
  providePane(pane);

  $effect(() => {
    if (pane.surface != null) return;
    return () => {
      if (search.pane === pane) search.close();
    };
  });
</script>

<div
  class="pane"
  role="group"
  aria-label={pane.surface != null ? "Surface pane" : "Agent pane"}
  bind:this={pane.element}
  onfocusin={() => workspace.focus(pane.id)}
  {@attach listen("mousedown", () => workspace.focus(pane.id))}
>
  {#if header || pane.surface != null}<PaneHeader />{/if}
  {#if pane.surface != null}
    <SurfaceView />
    {#if workspace.focused === pane}<Toast />{/if}
  {:else}
    <div class="middle">
      <Transcript />
      {#if search.pane === pane}<Search {pane} />{/if}
    </div>
    {#if workspace.focused === pane}<Toast />{/if}
    <Dialogs {tab} />
    <Footer />
  {/if}
</div>

<style>
  .pane { flex: 1; min-width: 0; min-height: 0; display: flex; flex-direction: column; background: var(--bg); }
  .middle { position: relative; flex: 1; min-height: 0; display: flex; }
</style>
