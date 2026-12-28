<script lang="ts">
  import { onMount, tick, untrack } from "svelte";
  import { usePane } from "../context.ts";
  import { labelFor } from "../keys.ts";
  import { search, type SearchHit } from "../search.svelte.ts";
  import { app } from "../state.svelte.ts";
  import { workspace } from "../stream.ts";
  import { kindsOf, openItem, rangeOf, textMatches } from "./find.ts";
  import Item from "./Item.svelte";
  import { MAX_LOADED_BYTES, type EntryRange, type Gap, type Item as TranscriptItem } from "./model.svelte.ts";
  import Queue from "./Queue.svelte";
  import { idsOf } from "./pages.ts";
  import { itemOf } from "./shown.ts";

  const pane = usePane();
  const transcript = $derived(pane.feed.transcript);

  /** How far from the view entries load, in pixels. */
  const LOAD_MARGIN_PX = 1500;
  /** The space above a prompt that a jump scrolls to, in pixels. */
  const PROMPT_MARGIN_PX = 20;
  /** The least space between a search match and the edges of the view, in pixels. */
  const MATCH_MARGIN_PX = 48;

  let view: HTMLElement;
  let list: HTMLElement;
  let atEnd = $state(true);
  let lastTop = 0;
  let lastWidth = 0;
  /** The item at the top of an unpinned view. `share` is the part of its height above the view. */
  let anchor: { item: Element; share: number } | null = null;
  /** The direction of a jump to a prompt that waits for entries to load. */
  let seeking: "previous" | "next" | null = null;
  let looking = 0;

  const prevKey = $derived(labelFor(app.options.keys, "web.prev_prompt"));
  const nextKey = $derived(labelFor(app.options.keys, "web.next_prompt"));
  const withKey = (label: string, key: string) => (key ? `${label} (${key})` : label);

  function measure() {
    atEnd = view.scrollHeight - view.scrollTop - view.clientHeight < 40;
    if (atEnd) pane.unseen = false;
  }

  /** Unpins the view after it scrolls up. Pins it again at the end. */
  function scrolled() {
    const top = view.scrollTop;
    if (top === lastTop || view.clientWidth !== lastWidth) return;
    seeking = null;
    holding = false;
    look();
    measure();
    if (atEnd) pane.pinned = true;
    else if (top < lastTop) pane.pinned = false;
    lastTop = top;
    anchor = pane.pinned ? null : topItem();
  }

  /** The index of the first element that ends below `top`. */
  function firstBelow(top: number) {
    let low = 0;
    let high = list.children.length;
    while (low < high) {
      const middle = (low + high) >> 1;
      if (list.children[middle].getBoundingClientRect().bottom > top) high = middle;
      else low = middle + 1;
    }
    return low;
  }

  function topItem() {
    const { top } = view.getBoundingClientRect();
    const item = list.children[firstBelow(top)];
    if (!item) return null;
    const rect = item.getBoundingClientRect();
    return rect.height > 0 ? { item, share: (top - rect.top) / rect.height } : null;
  }

  /** The elements in the view and at most `margin` pixels from it. */
  function near(margin: number) {
    const { top, bottom } = view.getBoundingClientRect();
    const elements: Element[] = [];
    for (let index = firstBelow(top - margin); index < list.children.length; index += 1) {
      const element = list.children[index];
      if (element.getBoundingClientRect().top > bottom + margin) break;
      elements.push(element);
    }
    return elements;
  }

  /** The entries to load for the part of `gap` that is closest to the view. */
  function wanted(gap: Gap, element: Element): EntryRange {
    const shown = view.getBoundingClientRect();
    const rect = element.getBoundingClientRect();
    if (rect.bottom <= shown.bottom) return { to: gap.to };
    if (rect.top >= shown.top) return { from: gap.from, to: gap.to };
    const share = (shown.top - rect.top) / rect.height;
    return { from: gap.from + Math.floor(share * (gap.to - gap.from + 1)), to: gap.to };
  }

  /** Loads the gap closest to the view, and unloads what showed least recently. */
  function look() {
    looking ||= requestAnimationFrame(() => {
      looking = 0;
      if (view.clientHeight === 0) return;
      const shown = view.getBoundingClientRect();
      let closest: { range: EntryRange; away: number } | null = null;
      for (const element of near(LOAD_MARGIN_PX)) {
        const item = itemOf(element);
        if (item?.kind !== "gap" || item.failed) continue;
        const rect = element.getBoundingClientRect();
        const away = Math.max(rect.top - shown.bottom, shown.top - rect.bottom, 0);
        if (!closest || away < closest.away) closest = { range: wanted(item, element), away };
      }
      if (closest) transcript.load(closest.range);
      const close = near(Math.max(2 * view.clientHeight, LOAD_MARGIN_PX)).map(itemOf).filter((item) => item !== undefined);
      const items = close.length === 0
        ? []
        : transcript.items.slice(transcript.items.indexOf(close[0]), transcript.items.lastIndexOf(close.at(-1)!) + 1);
      transcript.see(items);
      transcript.unload(MAX_LOADED_BYTES, kept(items), heightOf);
      markMatches();
    });
  }

  /** The items that must stay loaded: `items`, and those with selected text or an unsent input. */
  function kept(items: TranscriptItem[]) {
    const keep = new Set(items);
    const add = (node: Element | null) => {
      const item = node && itemOf(node);
      if (item) keep.add(item);
    };
    for (const field of list.querySelectorAll("input, textarea")) {
      if ((field as HTMLInputElement).value) add(childOf(field));
    }
    const selection = getSelection();
    if (selection && !selection.isCollapsed && selection.rangeCount > 0 && selection.containsNode(list, true)) {
      for (const element of list.children) if (selection.containsNode(element, true)) add(element);
    }
    return keep;
  }

  function childOf(node: Element) {
    return [...list.children].find((element) => element.contains(node)) ?? null;
  }

  function heightOf(items: TranscriptItem[]) {
    const wanted = new Set(items);
    const elements = [...list.children].filter((element) => wanted.has(itemOf(element)!));
    const last = elements.at(-1);
    return last && last.getBoundingClientRect().bottom - elements[0].getBoundingClientRect().top;
  }

  /** Keeps the end in sight in a pinned view. Any other view keeps its place in the text. */
  function resized() {
    const width = view.clientWidth;
    const wrapped = width !== lastWidth;
    lastWidth = width;
    if (wrapped && !pane.pinned && anchor?.item.isConnected) {
      const rect = anchor.item.getBoundingClientRect();
      view.scrollTop += rect.top + anchor.share * rect.height - view.getBoundingClientRect().top;
    } else if (pane.pinned) {
      view.scrollTop = view.scrollHeight;
    }
    if (holding) return showHeld();
    lastTop = view.scrollTop;
    measure();
    if (atEnd) pane.pinned = true;
    if (!wrapped) anchor = pane.pinned ? null : topItem();
    look();
  }

  // A transcript that starts again shows its end.
  let lastTranscript = pane.feed.transcript;
  let lastResets = lastTranscript.resets;
  let lastPlaced = lastTranscript.placed;
  let lastOutputs = lastTranscript.outputs;
  /** Where the elements in an unpinned view were before entries loaded or unloaded. */
  let places: { element: Element; top: number }[] = [];
  /** The entry at the top of a view that shows only a gap. */
  let topEntry: number | null = null;

  function savePlace() {
    const elements = near(0);
    places = elements.filter((element) => itemOf(element)?.kind !== "gap")
      .map((element) => ({ element, top: element.getBoundingClientRect().top }));
    const gap = elements[0] && itemOf(elements[0]);
    topEntry = places.length === 0 && gap?.kind === "gap" ? wanted(gap, elements[0]).from ?? null : null;
  }

  function restorePlace() {
    const place = places.find(({ element }) => element.isConnected);
    if (place) view.scrollTop += place.element.getBoundingClientRect().top - place.top;
    else if (topEntry !== null) {
      const entry = topEntry;
      const element = [...list.children].find((child) => {
        const item = itemOf(child);
        const ids = item && idsOf(item);
        return ids && item.kind !== "gap" && ids.to >= entry;
      });
      if (element) view.scrollTop += element.getBoundingClientRect().top - view.getBoundingClientRect().top;
    }
    places = [];
    topEntry = null;
  }

  $effect.pre(() => {
    const current = transcript;
    const resets = current.resets;
    const placed = current.placed;
    const outputs = current.outputs;
    if (current !== lastTranscript || resets !== lastResets) {
      lastTranscript = current;
      lastResets = resets;
      lastPlaced = placed;
      pane.pinned = true;
      pane.unseen = false;
    } else {
      if (placed !== lastPlaced) {
        lastPlaced = placed;
        if (!pane.pinned && view) savePlace();
      }
      if (outputs !== lastOutputs && !pane.pinned) {
        pane.unseen = true;
      }
    }
    lastOutputs = outputs;
  });

  $effect(() => {
    void transcript.placed;
    if (pane.pinned) {
      holding = false;
      view.scrollTop = view.scrollHeight;
    } else {
      restorePlace();
      anchor = topItem();
    }
    lastTop = view.scrollTop;
    measure();
    untrack(() => {
      if (seeking) jumpToPrompt(seeking);
      reveal();
      look();
    });
  });

  function scrollTo(top: number) {
    view.scrollTop = top;
    lastTop = view.scrollTop;
    measure();
    pane.pinned = atEnd;
    anchor = pane.pinned ? null : topItem();
  }

  function jumpToPrompt(direction: "previous" | "next") {
    seeking = null;
    const start = view.getBoundingClientRect().top + PROMPT_MARGIN_PX;
    const targets = [...list.querySelectorAll(":scope > .user:not(.queued), :scope > .gap:not(.failed)")]
      .map((element) => ({ element, offset: element.getBoundingClientRect().top - start }));
    const target = direction === "previous"
      ? targets.findLast(({ offset }) => offset < -1)
      : targets.find(({ offset }) => offset > 1);
    if (!target) {
      if (direction === "next") pane.pinned = true;
      else scrollTo(0);
      return;
    }
    const gap = itemOf(target.element);
    if (gap?.kind !== "gap") return scrollTo(view.scrollTop + target.offset);
    const { height } = target.element.getBoundingClientRect();
    scrollTo(view.scrollTop + target.offset + (direction === "previous" ? height : 0));
    transcript.load(direction === "previous" ? { to: gap.to } : { from: gap.from, to: gap.to });
    seeking = direction;
  }

  /** Whether the shown match keeps its place in the view, until the user scrolls. */
  let holding = false;
  /** The search match that the transcript showed last. */
  let held: { hit: SearchHit; item: TranscriptItem; element: Element | undefined } | null = null;

  $effect(() => {
    if (pane.target) untrack(reveal);
  });

  $effect(() => {
    void [search.query, search.filter, search.current, transcript.placed];
    markMatches();
  });

  $effect(() => () => clearMatches());

  function clearMatches() {
    if (search.pane !== pane) return;
    CSS.highlights?.delete("search");
    CSS.highlights?.delete("search-current");
  }

  function heldRange() {
    if (!held || held.hit !== search.current) return;
    const { item } = held;
    if (!held.element?.isConnected) held.element = [...list.querySelectorAll("*")].find((element) => itemOf(element) === item);
    return held.element && rangeOf(held.element, search.query, held.hit, search.later);
  }

  function markMatches() {
    if (!CSS.highlights || !view) return;
    if (search.pane !== pane || !search.open || !search.query) {
      held = null;
      holding = false;
      return clearMatches();
    }
    const shown = near(400).filter((element) => {
      const item = itemOf(element);
      return item && kindsOf(item).some((kind) => search.kinds.includes(kind));
    });
    CSS.highlights.set("search", new Highlight(...shown.flatMap((element) => textMatches(element, search.query).ranges)));
    const range = heldRange();
    if (!range) return void CSS.highlights.delete("search-current");
    const current = new Highlight(range);
    current.priority = 1;
    CSS.highlights.set("search-current", current);
  }

  /** Scrolls each box around `range` that hides it or shows it close to an edge, from the inside out. */
  function scrollToRange(range: Range) {
    for (let box = range.startContainer.parentElement; box; box = box.parentElement) {
      if (box !== view && (box.scrollHeight <= box.clientHeight + 1 || getComputedStyle(box).overflowY === "visible")) continue;
      const at = range.getBoundingClientRect();
      const frame = box.getBoundingClientRect();
      const margin = Math.min(MATCH_MARGIN_PX, box.clientHeight / 4);
      if (at.top < frame.top + margin || at.bottom > frame.bottom - margin) box.scrollTop += at.top - frame.top - box.clientHeight * 0.4;
      if (box === view) break;
    }
  }

  function showHeld() {
    if (!held) return;
    const range = heldRange();
    if (range) scrollToRange(range);
    else held.element?.scrollIntoView({ block: "nearest" });
    lastTop = view.scrollTop;
    anchor = topItem();
    measure();
    look();
  }

  /** Shows the entry of the pane's search match, and loads it first when needed. */
  function reveal() {
    const hit = pane.target;
    if (!hit || transcript.replaying) return;
    pane.pinned = false;
    const item = openItem(transcript.items, hit);
    if (item) {
      pane.target = null;
      held = { hit, item, element: undefined };
      holding = true;
      void tick().then(showHeld);
      return;
    }
    const gap = transcript.items.find((entry) => entry.kind === "gap" && entry.from <= hit.id && entry.to >= hit.id);
    if (gap?.kind !== "gap" || gap.failed) return;
    const element = [...list.children].find((child) => itemOf(child) === gap);
    if (element) {
      const { top, height } = element.getBoundingClientRect();
      const share = (hit.id - gap.from) / (gap.to - gap.from + 1);
      scrollTo(view.scrollTop + top + share * height - view.getBoundingClientRect().top);
      pane.pinned = false;
    }
    transcript.load({ from: hit.id, to: gap.to });
  }

  $effect(() => {
    const current = pane;
    current.jumpToPrompt = jumpToPrompt;
    return () => (current.jumpToPrompt = null);
  });

  onMount(() => {
    const resize = new ResizeObserver(resized);
    resize.observe(view);
    resize.observe(list);
    return () => {
      resize.disconnect();
      cancelAnimationFrame(looking);
    };
  });
</script>

<div class="wrap">
  <main id={workspace.focused === pane ? "transcript" : undefined} class:replaying={transcript.replaying} bind:this={view} onscroll={scrolled}>
    <div class="list" bind:this={list}>
      {#each transcript.items as item (item)}<Item {item} />{/each}
      <Queue />
    </div>
  </main>
  {#if !atEnd}
    <div class="pill-area">
      <div class="pill" class:unseen={pane.unseen} role="group" aria-label="Transcript navigation">
        <button aria-label="Previous prompt" title={withKey("Previous prompt", prevKey)} onclick={() => jumpToPrompt("previous")}>↑</button>
        <button class="jump" onclick={() => (pane.pinned = true)}>{pane.unseen ? "New output" : "Jump to bottom"}</button>
        <button aria-label="Next prompt" title={withKey("Next prompt", nextKey)} onclick={() => jumpToPrompt("next")}>↓</button>
      </div>
    </div>
  {/if}
</div>

<style>
  .wrap { position: relative; flex: 1; display: flex; min-width: 0; min-height: 0; }
  main {
    --transcript-end: 28px;
    flex: 1;
    overflow-y: auto;
    overflow-anchor: none;
    padding: 20px max(20px, calc((100% - var(--column)) / 2)) var(--transcript-end);
  }
  .list { display: flex; flex-direction: column; gap: 16px; }
  .pill-area {
    position: absolute;
    left: 0;
    right: 0;
    bottom: 12px;
    z-index: 2;
    container-type: inline-size;
    display: flex;
    justify-content: center;
    pointer-events: none;
  }
  .pill {
    display: flex;
    overflow: hidden;
    border: 1px solid var(--line);
    border-radius: 999px;
    background: var(--bg);
    color: var(--muted);
    font-size: var(--smaller);
    white-space: nowrap;
    box-shadow: 0 2px 8px rgb(0 0 0 / 10%);
    pointer-events: auto;
  }
  .pill button { border: 0; border-radius: 0; padding: 3px 10px; }
  .pill button + button { border-left: 1px solid var(--line); }
  .pill button:focus-visible { outline-offset: -2px; }
  .pill.unseen { border-color: var(--fg); background: var(--fg); color: var(--bg); font-weight: 600; }
  .pill.unseen button + button { border-left-color: color-mix(in srgb, var(--bg) 30%, transparent); }
  .pill.unseen button:hover { background: color-mix(in srgb, var(--bg) 15%, transparent); }
  @media (pointer: coarse) {
    .pill button { padding: 8px 14px; }
  }
  @container (max-width: 240px) {
    .pill button:not(.jump) { display: none; }
    .pill .jump { border-left: 0; }
  }
</style>
