<script lang="ts">
  import { onMount, tick } from "svelte";
  import { usePane } from "../context.ts";
  import { workspace } from "../stream.ts";
  import Item from "./Item.svelte";
  import Queue from "./Queue.svelte";

  const pane = usePane();
  const transcript = $derived(pane.feed.transcript);

  // How far above the view older history builds, in pixels.
  const OLDER_MARGIN_PX = 1500;

  let view: HTMLElement;
  let list: HTMLElement;
  let edge = $state<HTMLElement>();
  let atEnd = $state(true);
  let lastTop = 0;
  let building = false;

  function measure() {
    atEnd = view.scrollHeight - view.scrollTop - view.clientHeight < 40;
    if (atEnd) pane.unseen = false;
  }

  // Scrolling up unpins the view, and reaching the end pins it again.
  function scrolled() {
    const top = view.scrollTop;
    measure();
    if (atEnd) pane.pinned = true;
    else if (top < lastTop) pane.pinned = false;
    lastTop = top;
  }

  // The list grows as output streams, and the view shrinks as the footer
  // grows. Either way a pinned view keeps the end in sight.
  function resized() {
    if (pane.pinned) {
      view.scrollTop = view.scrollHeight;
      lastTop = view.scrollTop;
    }
    measure();
    if (atEnd) pane.pinned = true;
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
    } else if (savedTop !== null) {
      view.scrollTop = savedTop;
      lastTop = view.scrollTop;
      savedTop = null;
      measure();
    }
  });

  async function older() {
    if (building) return;
    building = true;
    const height = view.scrollHeight;
    if (transcript.buildOlder()) {
      await tick();
      view.scrollTop += view.scrollHeight - height;
      lastTop = view.scrollTop;
      measure();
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
    <button class="jump" class:unseen={pane.unseen} onclick={() => (pane.pinned = true)}>
      {pane.unseen ? "↓ New output" : "↓ Jump to bottom"}
    </button>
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
  .jump {
    position: absolute;
    left: 50%;
    transform: translateX(-50%);
    bottom: 12px;
    z-index: 2;
    border-radius: 999px;
    background: var(--bg);
    color: var(--muted);
    font-size: var(--smaller);
    padding: 3px 12px;
    box-shadow: 0 2px 8px rgb(0 0 0 / 10%);
  }
  .jump.unseen { border-color: var(--fg); background: var(--fg); color: var(--bg); font-weight: 600; }
</style>
