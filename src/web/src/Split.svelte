<script lang="ts">
  import type { Node, SplitNode, Tab } from "./layout.ts";
  import { panesOf, resetSplit, resizeSplit, weightsOf } from "./layout.ts";
  import { listen } from "./listen.ts";
  import PaneView from "./PaneView.svelte";
  import Self from "./Split.svelte";
  import { small } from "./state.svelte.ts";
  import { workspace } from "./stream.ts";

  let { node, tab, size = 1 }: { node: Node; tab: Tab; size?: number } = $props();

  const header = $derived(panesOf(tab.root).length > 1 && !small.current);
  const zoomed = $derived(tab.zoomed || small.current);
  const sizes = $derived("split" in node ? weightsOf(node) : []);

  let container = $state<HTMLDivElement | null>(null);
  let dragging = $state<number | null>(null);

  function startDrag(splitNode: SplitNode, index: number, event: PointerEvent) {
    if (event.button !== 0 || !container) return;
    event.preventDefault();
    const target = event.currentTarget as HTMLElement;
    const isRow = splitNode.split === "row";
    const rect = container.getBoundingClientRect();
    const dividerCount = splitNode.children.length - 1;
    const totalPx = Math.max((isRow ? rect.width : rect.height) - dividerCount, 1);
    const startPos = isRow ? event.clientX : event.clientY;
    const startSizes = [...weightsOf(splitNode)];
    const totalWeight = startSizes.reduce((a, b) => a + b, 0);
    const minPx = isRow ? 140 : 100;
    const minShare = (minPx / totalPx) * totalWeight;
    const bodyClass = isRow ? "resizing-row" : "resizing-column";

    dragging = index;
    document.body.classList.add(bodyClass);
    target.setPointerCapture?.(event.pointerId);

    const onMove = (move: PointerEvent) => {
      const deltaPx = (isRow ? move.clientX : move.clientY) - startPos;
      const deltaWeight = (deltaPx / totalPx) * totalWeight;
      resizeSplit(splitNode, index, deltaWeight, minShare, startSizes);
    };

    const finish = () => {
      dragging = null;
      document.body.classList.remove(bodyClass);
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", finish);
      window.removeEventListener("pointercancel", finish);
      workspace.save();
    };

    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", finish);
    window.addEventListener("pointercancel", finish);
  }

  function equalize(splitNode: SplitNode) {
    resetSplit(splitNode);
    workspace.save();
  }
</script>

{#if "pane" in node}
  {@const pane = workspace.panes.get(node.pane)}
  {#if pane}
    <div
      class="cell"
      style:flex-grow={size}
      class:zoomed={zoomed && tab.focused === node.pane}
      class:focused={tab.focused === node.pane}
    >
      <PaneView {pane} {tab} {header} />
    </div>
  {/if}
{:else}
  <div class="cell split {node.split}" style:flex-grow={size} bind:this={container}>
    {#each node.children as child, i (child)}
      <Self node={child} {tab} size={sizes[i] ?? 1} />
      {#if !zoomed && i + 1 < node.children.length}
        <div
          class="divider {node.split}"
          class:dragging={dragging === i}
          role="separator"
          aria-orientation={node.split === "row" ? "vertical" : "horizontal"}
          aria-label={node.split === "row" ? "Resize split horizontally" : "Resize split vertically"}
          {@attach listen("pointerdown", (event) => startDrag(node, i, event))}
          ondblclick={() => equalize(node)}
        ></div>
      {/if}
    {/each}
  </div>
{/if}

<style>
  .cell { flex: 1 1 0; min-width: 0; min-height: 0; display: flex; }
  .row { flex-direction: row; }
  .column { flex-direction: column; }
  .divider {
    flex: 0 0 1px;
    background: var(--line);
    position: relative;
    z-index: 2;
    touch-action: none;
    transition: background-color 120ms ease;
  }
  .divider::after {
    content: "";
    position: absolute;
  }
  .divider.row { cursor: col-resize; }
  .divider.row::after { inset: 0 -4px; }
  .divider.column { cursor: row-resize; }
  .divider.column::after { inset: -4px 0; }
  .divider:hover, .divider.dragging { background: var(--accent); }
  .divider.dragging::before {
    content: "";
    position: absolute;
    background: var(--accent);
    opacity: 0.35;
  }
  .divider.row.dragging::before { inset: 0 -1px; }
  .divider.column.dragging::before { inset: -1px 0; }
  :global(body.resizing-row), :global(body.resizing-row *) { cursor: col-resize !important; user-select: none !important; }
  :global(body.resizing-column), :global(body.resizing-column *) { cursor: row-resize !important; user-select: none !important; }
  :global(body.resizing-row iframe), :global(body.resizing-column iframe) { pointer-events: none !important; }
  :global(.zooming) .cell:not(.split, .zoomed) { visibility: hidden; }
  .zoomed { position: absolute; inset: 0; z-index: 1; }
</style>
