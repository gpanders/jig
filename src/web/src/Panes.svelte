<script lang="ts">
  import { untrack } from "svelte";
  import { drag } from "./drag.svelte.ts";
  import type { Divider, Frame, Place, Tab } from "./layout.ts";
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
  const places = $derived(placesOf(drag.preview ?? workspace.layout, small.current));
  const dividers = $derived.by(() => {
    const { tab } = workspace;
    return !tab || tab.zoomed || small.current || drag.preview ? [] : frames(tab.root).dividers;
  });

  const percent = (share: number) => `${share * 100}%`;
  const at = ({ x, y, w, h }: Frame) =>
    `left: ${percent(x)}; top: ${percent(y)}; width: ${percent(w)}; height: ${percent(h)}`;

  const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");
  const SLIDE: KeyframeAnimationOptions = { duration: 180, easing: "cubic-bezier(.2, 0, 0, 1)" };

  /** Slides an element from its last place to each new one during a drag. */
  function slides(place: () => Place) {
    let last: DOMRect | null = null;
    let animation: Animation | null = null;
    return (element: HTMLElement) => {
      $effect.pre(() => {
        const { visible } = place();
        void place().frame;
        last = visible && untrack(() => drag.item) && !reducedMotion.matches ? element.getBoundingClientRect() : null;
      });
      $effect(() => {
        const { visible } = place();
        if (!last || !visible) return;
        animation?.cancel();
        const next = element.getBoundingClientRect();
        const dx = last.left - next.left;
        const dy = last.top - next.top;
        const right = Math.max(0, next.width - last.width);
        const bottom = Math.max(0, next.height - last.height);
        if (!dx && !dy && !right && !bottom) return;
        animation = element.animate(
          [
            { transform: `translate(${dx}px, ${dy}px)`, clipPath: `inset(0 ${right}px ${bottom}px 0)` },
            { transform: "none", clipPath: "inset(0)" },
          ],
          SLIDE,
        );
      });
    };
  }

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

<div class="area" bind:this={() => area, (element) => (drag.area = area = element)}>
  {#each workspace.panes.values() as pane (pane.id)}
    {@const tab = tabs.get(pane.id)}
    {@const place = places.get(pane.id)}
    {#if tab && place}
      <div class="cell" style={at(place.frame)} inert={!place.visible} {@attach slides(() => place)}>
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
  {#if drag.hole}<div class="hole" style={at(drag.hole)}></div>{/if}
</div>
{#if drag.item}<div class="label" style:left={`${drag.x}px`} style:top={`${drag.y}px`}>{drag.item.label}</div>{/if}

<style>
  .area { position: absolute; inset: 0; overflow: hidden; }
  .cell { position: absolute; display: flex; }
  .cell[inert] { visibility: hidden; }
  .hole {
    position: absolute; z-index: 3; pointer-events: none; border: 2px solid var(--accent); border-radius: 6px;
    background: color-mix(in srgb, var(--accent) 18%, transparent);
  }
  @media (prefers-reduced-motion: no-preference) {
    .hole { transition: .18s cubic-bezier(.2, 0, 0, 1); transition-property: left, top, width, height; }
  }
  .label {
    position: fixed; z-index: 20; pointer-events: none; transform: translate(10px, 10px);
    max-width: 32ch; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
    padding: 4px 10px; border: 1px solid var(--accent); border-radius: 6px; background: var(--bg);
    font-size: var(--smaller); box-shadow: 0 6px 18px rgb(0 0 0 / 25%);
  }
  :global(body.moving-pane), :global(body.moving-pane *) { cursor: grabbing !important; user-select: none !important; }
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
  :global(body.resizing-row iframe), :global(body.resizing-column iframe), :global(body.moving-pane iframe) { pointer-events: none !important; }
</style>
