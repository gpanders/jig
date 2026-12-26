<script lang="ts">
  import { onMount, tick } from "svelte";
  import { usePane } from "../context.ts";
  import { labelFor } from "../keys.ts";
  import { app } from "../state.svelte.ts";
  import { workspace } from "../stream.ts";
  import Item from "./Item.svelte";
  import Queue from "./Queue.svelte";

  const pane = usePane();
  const transcript = $derived(pane.feed.transcript);

  // How far above the view older history builds, in pixels.
  const OLDER_MARGIN_PX = 1500;
  /** The space above a prompt that a jump scrolls to, in pixels. */
  const PROMPT_MARGIN_PX = 20;

  let view: HTMLElement;
  let list: HTMLElement;
  let edge = $state<HTMLElement>();
  let atEnd = $state(true);
  let lastTop = 0;
  let lastWidth = 0;
  /** The item at the top of an unpinned view. `share` is the part of its height above the view. */
  let anchor: { item: Element; share: number } | null = null;
  let building = false;
  /** Whether a jump to the previous prompt waits at the top for older history. */
  let seeking = false;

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
    measure();
    if (atEnd) pane.pinned = true;
    else if (top < lastTop) pane.pinned = false;
    lastTop = top;
    anchor = pane.pinned ? null : topItem();
  }

  function topItem() {
    const { top } = view.getBoundingClientRect();
    const items = list.children;
    let low = 0;
    let high = items.length;
    while (low < high) {
      const middle = (low + high) >> 1;
      if (items[middle].getBoundingClientRect().bottom > top) high = middle;
      else low = middle + 1;
    }
    const item = items[low];
    if (!item) return null;
    const rect = item.getBoundingClientRect();
    return rect.height > 0 ? { item, share: (top - rect.top) / rect.height } : null;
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
    lastTop = view.scrollTop;
    measure();
    if (atEnd) pane.pinned = true;
    if (!wrapped) anchor = pane.pinned ? null : topItem();
  }

  // A transcript that starts again shows its end.
  let lastTranscript = pane.feed.transcript;
  let lastResets = lastTranscript.resets;
  let lastRefreshes = lastTranscript.refreshes;
  let lastOutputs = lastTranscript.outputs;
  let savedTop: number | null = null;

  $effect.pre(() => {
    const current = transcript;
    const resets = current.resets;
    const refreshes = current.refreshes;
    const outputs = current.outputs;
    if (current !== lastTranscript || resets !== lastResets) {
      lastTranscript = current;
      lastResets = resets;
      lastRefreshes = refreshes;
      savedTop = null;
      pane.pinned = true;
      pane.unseen = false;
    } else {
      if (refreshes !== lastRefreshes) {
        lastRefreshes = refreshes;
        if (!pane.pinned && view) savedTop = view.scrollTop;
      }
      if (outputs !== lastOutputs && !pane.pinned) {
        pane.unseen = true;
      }
    }
    lastOutputs = outputs;
  });

  $effect(() => {
    void transcript.refreshes;
    if (pane.pinned) {
      view.scrollTop = view.scrollHeight;
      lastTop = view.scrollTop;
      savedTop = null;
      measure();
    } else if (savedTop !== null) {
      view.scrollTop = savedTop;
      lastTop = view.scrollTop;
      savedTop = null;
      measure();
    }
  });

  function scrollTo(top: number) {
    view.scrollTop = top;
    lastTop = view.scrollTop;
    measure();
    pane.pinned = atEnd;
    anchor = pane.pinned ? null : topItem();
  }

  function jumpToPrompt(direction: "previous" | "next") {
    seeking = false;
    const start = view.getBoundingClientRect().top + PROMPT_MARGIN_PX;
    const offsets = [...list.querySelectorAll(":scope > .user:not(.queued)")]
      .map((prompt) => prompt.getBoundingClientRect().top - start);
    const offset = direction === "previous"
      ? offsets.findLast((value) => value < -1)
      : offsets.find((value) => value > 1);
    if (offset !== undefined) scrollTo(view.scrollTop + offset);
    else if (direction === "next") pane.pinned = true;
    else {
      scrollTo(0);
      seeking = transcript.older >= 0;
    }
  }

  $effect(() => {
    const current = pane;
    current.jumpToPrompt = jumpToPrompt;
    return () => (current.jumpToPrompt = null);
  });

  async function older() {
    if (building) return;
    building = true;
    const height = view.scrollHeight;
    if (transcript.buildOlder()) {
      await tick();
      const atTop = view.scrollTop === 0;
      view.scrollTop += view.scrollHeight - height;
      lastTop = view.scrollTop;
      measure();
      if (seeking && atTop) jumpToPrompt("previous");
      else seeking = false;
    }
    building = false;
  }

  let observer: IntersectionObserver;

  onMount(() => {
    const resize = new ResizeObserver(resized);
    resize.observe(view);
    resize.observe(list);
    observer = new IntersectionObserver((entries) => entries.some((entry) => entry.isIntersecting) && older(), {
      root: view,
      rootMargin: `${OLDER_MARGIN_PX}px 0px 0px 0px`,
    });
    return () => {
      resize.disconnect();
      observer.disconnect();
    };
  });

  // Observing again reports the edge's place at once, so building goes on
  // while the edge stays near.
  $effect(() => {
    void transcript.older;
    void transcript.olderTick;
    if (!edge || !observer) return;
    const target = edge;
    observer.observe(target);
    return () => observer.unobserve(target);
  });
</script>

<div class="wrap">
  <main id={workspace.focused === pane ? "transcript" : undefined} class:replaying={transcript.replaying} bind:this={view} onscroll={scrolled}>
    {#if transcript.older >= 0}<div class="edge" bind:this={edge}></div>{/if}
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
  .wrap { position: relative; flex: 1; display: flex; min-height: 0; }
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
