<script lang="ts">
  import type { Divider, Frame, Tab } from "./layout.ts";
  import { frames, panesOf, placesOf, resetSplit, resizeSplit, weightsOf } from "./layout.ts";
  import { listen } from "./listen.ts";
  import PaneView from "./PaneView.svelte";
  import { small } from "./state.svelte.ts";
  import { workspace } from "./stream.ts";

  let area = $state<HTMLDivElement | null>(null);
  let resizing = $state<number | null>(null);

  const tabs = $derived(new Map<number, Tab>(
    workspace.layout.tabs.flatMap((tab) => panesOf(tab.root).map((id) => [id, tab] as const)),
  ));
  const places = $derived(placesOf(workspace.layout, small.current));
  const dividers = $derived.by(() => {
    const { tab } = workspace;
    return !tab || tab.zoomed || small.current ? [] : frames(tab.root).dividers;
  });

  const percent = (share: number) => `${share * 100}%`;
  const at = ({ x, y, w, h }: Frame) =>
    `left: ${percent(x)}; top: ${percent(y)}; width: ${percent(w)}; height: ${percent(h)}`;

  function startResize({ node, index, frame }: Divider, at: number, event: PointerEvent) {
    if (event.button !== 0 || !area) return;
    event.preventDefault();
    const target = event.currentTarget as HTMLElement;
    const isRow = node.split === "row";
    const rect = area.getBoundingClientRect();
    const totalPx = Math.max(isRow ? rect.width * frame.w : rect.height * frame.h, 1);
    const startPos = isRow ? event.clientX : event.clientY;
    const startSizes = [...weightsOf(node)];
    const totalWeight = startSizes.reduce((a, b) => a + b, 0);
    const minShare = ((isRow ? 140 : 100) / totalPx) * totalWeight;
    const bodyClass = isRow ? "resizing-row" : "resizing-column";

    resizing = at;
    document.body.classList.add(bodyClass);
    target.setPointerCapture?.(event.pointerId);

    const onMove = (move: PointerEvent) => {
      const delta = (isRow ? move.clientX : move.clientY) - startPos;
      resizeSplit(node, index, (delta / totalPx) * totalWeight, minShare, startSizes);
    };

    const finish = () => {
      resizing = null;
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
</script>

<div class="area" bind:this={area}>
  {#each workspace.panes.values() as pane (pane.id)}
    {@const tab = tabs.get(pane.id)}
    {@const place = places.get(pane.id)}
    {#if tab && place}
      <div class="cell" style={at(place.frame)} inert={!place.visible}>
        <PaneView {pane} {tab} header={!place.alone && !small.current} />
      </div>
    {/if}
  {/each}
  {#each dividers as divider, i}
    {@const { node, x, y, frame } = divider}
    <div
      class="divider {node.split}"
      class:dragging={resizing === i}
      style:left={percent(x)}
      style:top={percent(y)}
      style:width={node.split === "row" ? null : percent(frame.w)}
      style:height={node.split === "row" ? percent(frame.h) : null}
      role="separator"
      aria-orientation={node.split === "row" ? "vertical" : "horizontal"}
      aria-label={node.split === "row" ? "Resize split horizontally" : "Resize split vertically"}
      {@attach listen("pointerdown", (event) => startResize(divider, i, event))}
      ondblclick={() => {
        resetSplit(node);
        workspace.save();
      }}
    ></div>
  {/each}
</div>

<style>
  .area { position: absolute; inset: 0; overflow: hidden; }
  .cell { position: absolute; display: flex; }
  .cell[inert] { visibility: hidden; }
  .divider {
    background: var(--line);
    position: absolute;
    z-index: 2;
    touch-action: none;
    transition: background-color 120ms ease;
  }
  .divider::after {
    content: "";
    position: absolute;
  }
  .divider.row { width: 1px; cursor: col-resize; }
  .divider.row::after { inset: 0 -4px; }
  .divider.column { height: 1px; cursor: row-resize; }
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
</style>
