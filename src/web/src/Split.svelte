<script lang="ts">
  import type { Node, Tab } from "./layout.ts";
  import { panesOf } from "./layout.ts";
  import PaneView from "./PaneView.svelte";
  import Self from "./Split.svelte";
  import { small } from "./state.svelte.ts";
  import { workspace } from "./stream.ts";

  let { node, tab }: { node: Node; tab: Tab } = $props();

  const header = $derived(panesOf(tab.root).length > 1 && !small.current);
  const zoomed = $derived(tab.zoomed || small.current);
</script>

{#if "pane" in node}
  {@const pane = workspace.panes.get(node.pane)}
  {#if pane}
    <div class="cell" class:zoomed={zoomed && tab.focused === node.pane} class:focused={tab.focused === node.pane}>
      <PaneView {pane} {tab} {header} />
    </div>
  {/if}
{:else}
  <div class="cell split {node.split}">
    {#each node.children as child (child)}<Self node={child} {tab} />{/each}
  </div>
{/if}

<style>
  .cell { flex: 1 1 0; min-width: 0; min-height: 0; display: flex; }
  .row { flex-direction: row; }
  .column { flex-direction: column; }
  .row > :global(.cell + .cell) { border-left: 1px solid var(--line); }
  .column > :global(.cell + .cell) { border-top: 1px solid var(--line); }
  :global(.zooming) .cell:not(.split, .zoomed) { visibility: hidden; }
  .zoomed { position: absolute; inset: 0; z-index: 1; }
</style>
