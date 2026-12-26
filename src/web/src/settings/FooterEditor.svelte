<script lang="ts">
  import { listen } from "../listen.ts";
  import { contextStyles, defaultContextStyle, type ContextStyle, type FooterPart } from "../options.ts";
  import { partName } from "../footer/value.ts";
  import { app, small } from "../state.svelte.ts";
  import { focusedConnection, workspace } from "../stream.ts";
  import { dropIndex, partLabel, placePart, unusedParts } from "./footer.ts";
  import Segmented from "./Segmented.svelte";

  const START_PX = 5;
  const styleNames: Record<ContextStyle, string> = { bar: "Bar", ring: "Ring", percent: "%", tokens: "Tokens" };

  type Drag = { part: FooterPart; from: number | null; x: number; y: number; to: number | null };

  let box = $state<HTMLElement>();
  let drag = $state<Drag | null>(null);
  let selected = $state<number | null>(null);
  let dragged = false;

  const footer = $derived(app.options.footer);
  const variables = $derived(Object.keys(focusedConnection()?.varsFor(workspace.focused?.agent ?? "") ?? {}));
  const unused = $derived(unusedParts(footer, variables));
  const chosen = $derived(selected === null ? undefined : footer[selected]);

  function place(part: FooterPart, from: number | null, to: number | null) {
    app.set("footer", placePart(footer, part, from, to));
    selected = from !== null && to !== null && from < to ? to - 1 : to;
  }

  function replace(part: FooterPart) {
    app.set("footer", footer.map((other, index) => (index === selected ? part : other)));
  }

  function target(x: number, y: number): number | null {
    const bounds = box?.getBoundingClientRect();
    if (!box || !bounds || x < bounds.left || x > bounds.right || y < bounds.top || y > bounds.bottom) return null;
    return dropIndex([...box.querySelectorAll("[data-chip]")].map((chip) => chip.getBoundingClientRect()), x, y);
  }

  function press(event: PointerEvent, part: FooterPart, from: number | null) {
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
      if (type === "pointerup" && dropped && (dropped.from !== null || dropped.to !== null)) place(part, from, dropped.to);
    };
    chip.addEventListener("pointermove", move);
    chip.addEventListener("pointerup", end);
    chip.addEventListener("pointercancel", end);
  }

  function tap(event: MouseEvent, part: FooterPart, from: number | null) {
    if (dragged && event.detail > 0) return;
    if (from === null) place(part, null, footer.length);
    else selected = selected === from ? null : from;
  }

  function step(by: -1 | 1) {
    if (selected === null || chosen === undefined) return;
    if (selected + by < 0 || selected + by >= footer.length) return;
    place(chosen, selected, by < 0 ? selected - 1 : selected + 2);
  }
</script>

{#snippet chip(part: FooterPart, from: number | null)}
  <button
    type="button"
    class="chip"
    class:on={from !== null && selected === from}
    class:lifted={drag?.part === part && drag.from === from}
    data-chip={from === null ? undefined : ""}
    aria-label={from === null ? `Add ${partLabel(part)}` : `${partLabel(part)}, ${from + 1} of ${footer.length}`}
    {@attach listen("pointerdown", (event) => press(event, part, from))}
    onclick={(event) => tap(event, part, from)}
  >
    <span class="grip" aria-hidden="true">⠿</span>{partLabel(part)}
  </button>
{/snippet}

<div class="editor" class:over={drag !== null && drag.to !== null} bind:this={box} role="group" aria-label="Footer parts">
  {#each footer as part, index}
    {#if drag?.to === index}<span class="gap"></span>{/if}
    {@render chip(part, index)}
  {/each}
  {#if drag?.to === footer.length}<span class="gap"></span>{/if}
</div>

{#if selected !== null && chosen !== undefined}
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
    <div class="line buttons">
      <button type="button" onclick={() => step(-1)} disabled={selected === 0}>Move left</button>
      <button type="button" onclick={() => step(1)} disabled={selected === footer.length - 1}>Move right</button>
      <button type="button" class="remove" onclick={() => place(chosen, selected, null)}>Remove</button>
    </div>
  </div>
{/if}

<h4>Add</h4>
<div class="unused">
  {#each unused as part (part)}{@render chip(part, null)}{/each}
  <button type="button" class="chip" onclick={() => place({ text: "·" }, null, footer.length)}>Text…</button>
</div>
<p>Drag a part, or select it for its options. Spacers share the free space. Names that start with <code>var.</code> come from your scripts.</p>

{#if drag}
  <span class="chip floating" style:left={`${drag.x}px`} style:top={`${drag.y}px`}><span class="grip">⠿</span>{partLabel(drag.part)}</span>
{/if}

<style>
  .editor {
    display: flex; flex-wrap: wrap; align-items: center; gap: 8px; min-height: 52px; padding: 9px 10px;
    border: 1px solid var(--line); border-radius: 10px;
  }
  .editor.over { background: color-mix(in srgb, var(--accent) 7%, transparent); }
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
