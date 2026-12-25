<script lang="ts">
  import { contextStyles, defaultContextStyle, type ContextStyle, type FooterPart } from "../options.ts";
  import { partName } from "../footer/value.ts";
  import { app, small } from "../state.svelte.ts";
  import { focusedConnection, workspace } from "../stream.ts";
  import { dropIndex, partLabel, placePart, unusedParts, type Place, type Side } from "./footer.ts";
  import Segmented from "./Segmented.svelte";

  const START_PX = 5;
  const sides: Side[] = ["left", "right"];
  const styleNames: Record<ContextStyle, string> = { bar: "Bar", ring: "Ring", percent: "%", tokens: "Tokens" };

  type Drag = { part: FooterPart; from: Place | null; x: number; y: number; to: Place | null };

  let boxes = $state<Record<Side, HTMLElement | undefined>>({ left: undefined, right: undefined });
  let drag = $state<Drag | null>(null);
  let selected = $state<Place | null>(null);
  let dragged = false;

  const footer = $derived(app.options.footer);
  const variables = $derived(Object.keys(focusedConnection()?.varsFor(workspace.focused?.agent ?? "") ?? {}));
  const unused = $derived(unusedParts(footer, variables));
  const chosen = $derived(selected ? footer[selected.side][selected.index] : undefined);

  function place(part: FooterPart, from: Place | null, to: Place | null) {
    app.set("footer", placePart(footer, part, from, to));
    selected = to && { side: to.side, index: from?.side === to.side && from.index < to.index ? to.index - 1 : to.index };
  }

  function replace(part: FooterPart) {
    if (!selected) return;
    const next = { left: [...footer.left], right: [...footer.right] };
    next[selected.side][selected.index] = part;
    app.set("footer", next);
  }

  function target(x: number, y: number): Place | null {
    for (const side of sides) {
      const box = boxes[side];
      const bounds = box?.getBoundingClientRect();
      if (!box || !bounds || x < bounds.left || x > bounds.right || y < bounds.top || y > bounds.bottom) continue;
      const chips = [...box.querySelectorAll("[data-chip]")].map((chip) => chip.getBoundingClientRect());
      return { side, index: dropIndex(chips, x, y) };
    }
    return null;
  }

  function press(event: PointerEvent, part: FooterPart, from: Place | null) {
    if (event.button !== 0) return;
    const { clientX, clientY, pointerId } = event;
    const chip = event.currentTarget as HTMLElement;
    chip.setPointerCapture(pointerId);
    dragged = false;
    const move = ({ clientX: x, clientY: y }: PointerEvent) => {
      if (!drag && Math.hypot(x - clientX, y - clientY) < START_PX) return;
      dragged = true;
      drag = { part, from, x, y, to: target(x, y) };
    };
    const end = ({ type }: PointerEvent) => {
      chip.removeEventListener("pointermove", move);
      chip.removeEventListener("pointerup", end);
      chip.removeEventListener("pointercancel", end);
      const dropped = drag;
      drag = null;
      if (type === "pointerup" && dropped && (dropped.from || dropped.to)) place(part, from, dropped.to);
    };
    chip.addEventListener("pointermove", move);
    chip.addEventListener("pointerup", end);
    chip.addEventListener("pointercancel", end);
  }

  function tap(event: MouseEvent, part: FooterPart, from: Place | null) {
    if (dragged && event.detail > 0) return;
    if (from) selected = selected?.side === from.side && selected.index === from.index ? null : from;
    else place(part, null, { side: "right", index: footer.right.length });
  }

  function step(by: -1 | 1) {
    if (!selected || chosen === undefined) return;
    const { side, index } = selected;
    if (index + by < 0 || index + by >= footer[side].length) return;
    place(chosen, selected, { side, index: by < 0 ? index - 1 : index + 2 });
  }
</script>

{#snippet chip(part: FooterPart, from: Place | null)}
  <button
    type="button"
    class="chip"
    class:on={from != null && selected?.side === from.side && selected.index === from.index}
    class:lifted={drag != null && drag.part === part && drag.from?.side === from?.side && drag.from?.index === from?.index}
    data-chip={from ? "" : undefined}
    aria-label={from ? `${partLabel(part)}, ${from.side} side` : `Add ${partLabel(part)}`}
    onpointerdown={(event) => press(event, part, from)}
    onclick={(event) => tap(event, part, from)}
  >
    <span class="grip" aria-hidden="true">⠿</span>{partLabel(part)}
  </button>
{/snippet}

<div class="editor">
  {#each sides as side (side)}
    <div class="side" class:over={drag?.to?.side === side} bind:this={boxes[side]} role="group" aria-label={`Footer, ${side} side`}>
      <span class="caption">{side === "left" ? "Left" : "Right"}</span>
      {#each footer[side] as part, index}
        {#if drag?.to?.side === side && drag.to.index === index}<span class="gap"></span>{/if}
        {@render chip(part, { side, index })}
      {/each}
      {#if drag?.to?.side === side && drag.to.index === footer[side].length}<span class="gap"></span>{/if}
    </div>
  {/each}
</div>

{#if selected && chosen !== undefined}
  <div class="options" role="group" aria-label={`${partLabel(chosen)} options`}>
    <h4>{partLabel(chosen)}</h4>
    {#if partName(chosen) === "context"}
      <div class="line">
        <span>Show as</span>
        <Segmented
          label="Show as"
          names={Object.fromEntries(contextStyles.map((style) => [style, styleNames[style]]))}
          value={typeof chosen === "object" && "as" in chosen ? chosen.as : defaultContextStyle(small.current)}
          change={(as) => replace({ part: "context", as: as as ContextStyle })}
        />
      </div>
    {:else if typeof chosen === "object" && "text" in chosen}
      <label class="line"><span>Text</span><input type="text" value={chosen.text} oninput={(event) => replace({ text: event.currentTarget.value })} /></label>
    {/if}
    <div class="line">
      <span>Side</span>
      <Segmented
        label="Side"
        names={{ left: "Left", right: "Right" }}
        value={selected.side}
        change={(side) => side !== selected!.side && place(chosen, selected, { side: side as Side, index: footer[side as Side].length })}
      />
    </div>
    <div class="line buttons">
      <button type="button" onclick={() => step(-1)} disabled={selected.index === 0}>Move left</button>
      <button type="button" onclick={() => step(1)} disabled={selected.index === footer[selected.side].length - 1}>Move right</button>
      <button type="button" class="remove" onclick={() => place(chosen, selected, null)}>Remove</button>
    </div>
  </div>
{/if}

<h4>Add</h4>
<div class="unused">
  {#each unused as part (part)}{@render chip(part, null)}{/each}
  <button type="button" class="chip" onclick={() => place({ text: "·" }, null, { side: "right", index: footer.right.length })}>Text…</button>
</div>
<p>Drag a part, or select it for its options. Names that start with <code>var.</code> come from your scripts.</p>

{#if drag}
  <span class="chip floating" style:left={`${drag.x}px`} style:top={`${drag.y}px`}><span class="grip">⠿</span>{partLabel(drag.part)}</span>
{/if}

<style>
  .editor { overflow: hidden; border: 1px solid var(--line); border-radius: 10px; }
  .side { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; min-height: 52px; padding: 9px 10px; }
  .side + .side { border-top: 1px dashed var(--line); }
  .side.over { background: color-mix(in srgb, var(--accent) 7%, transparent); }
  .caption { width: 38px; color: var(--muted); font-size: var(--smaller); }
  .chip {
    display: inline-flex; align-items: center; gap: 7px; min-height: 32px; padding: 3px 10px; border-radius: 8px;
    background: var(--soft); color: var(--fg); white-space: nowrap; cursor: grab; touch-action: none;
    user-select: none; -webkit-user-select: none; -webkit-touch-callout: none;
  }
  .chip.on { border-color: var(--accent); }
  .chip.lifted { opacity: .35; }
  .grip { color: var(--faint); }
  .floating {
    position: fixed; z-index: 10; border: 1px solid var(--accent); transform: translate(-50%, -60%) rotate(-2deg);
    box-shadow: 0 8px 20px rgb(0 0 0 / 30%); pointer-events: none;
  }
  .gap { width: 60px; height: 32px; border: 2px dashed var(--accent); border-radius: 8px; }
  .unused { display: flex; flex-wrap: wrap; gap: 8px; }
  h4 { margin: 14px 0 8px; color: var(--muted); font-size: var(--smaller); font-weight: 600; }
  .options { margin-top: 12px; padding: 0 12px 10px; border: 1px solid var(--line); border-radius: 10px; }
  .line { display: flex; align-items: center; gap: 8px; min-height: 40px; }
  .line > span { flex: 1; }
  .buttons button:disabled { opacity: .4; cursor: default; }
  .remove { margin-left: auto; color: var(--error); }
  p { margin: 10px 0 0; color: var(--muted); font-size: var(--smaller); }
  code { font-family: var(--mono); }
  @media (max-width: 760px) {
    .chip, .gap { min-height: 40px; }
    .buttons button { min-height: 40px; }
    .line + .line { margin-top: 12px; }
    .options { padding-bottom: 12px; }
  }
</style>
