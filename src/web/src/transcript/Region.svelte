<script lang="ts">
  import { onMount, tick } from "svelte";
  import type { Part } from "$protocol";
  import type { Snippet } from "svelte";
  import CopyButton from "../CopyButton.svelte";
  import Icon from "../Icon.svelte";
  import { usePane } from "../context.ts";

  let { kind, text, copyText = text, parts = [], follow, failed = false, full = $bindable(false), children }: {
    kind: "input" | "output";
    text: string;
    copyText?: string;
    parts?: Part[];
    /** Whether the region stays at the end of growing content until the user scrolls up. */
    follow: boolean;
    failed?: boolean;
    /** Whether the region shows all of its content instead of at most 20 lines. */
    full?: boolean;
    children: Snippet;
  } = $props();

  const pane = usePane();
  let section: HTMLElement;
  let view: HTMLElement;
  let content: HTMLElement;
  let taller = $state(false);
  let pinned = true;
  let lastTop = 0;

  function hasStructuredPart(parts: Part[], depth = 0): boolean {
    if (depth >= 16) return false;
    return parts.some(
      (part) =>
        part.fold != null ||
        part.layout === "tabs" ||
        part.bundle?.["text/x-diff"] != null ||
        (part.parts != null && part.parts.length > 0 && hasStructuredPart(part.parts, depth + 1)),
    );
  }

  const lines = $derived.by(() => {
    if ((!taller && !full) || hasStructuredPart(parts)) return 0;
    const trimmed = text.replace(/\n+$/, "");
    return trimmed ? trimmed.split("\n").length : 0;
  });

  function resized() {
    taller = view.scrollHeight > view.clientHeight + 1;
    if (!follow || !pinned) return;
    view.scrollTop = view.scrollHeight;
    lastTop = view.scrollTop;
  }

  function scrolled() {
    const top = view.scrollTop;
    if (view.scrollHeight - top - view.clientHeight < 2) pinned = true;
    else if (top < lastTop) pinned = false;
    lastTop = top;
  }

  async function toggleFull() {
    full = !full;
    if (full) return pane.expand();
    await tick();
    section.scrollIntoView({ block: "nearest" });
  }

  onMount(() => {
    const observer = new ResizeObserver(resized);
    observer.observe(view);
    observer.observe(content);
    return () => observer.disconnect();
  });
</script>

<div class="section {kind}" class:failed class:full bind:this={section}>
  <div class="view" bind:this={view} onscroll={scrolled}>
    <pre bind:this={content}>{@render children()}</pre>
  </div>
  {#if copyText}<div class="copy-corner"><CopyButton label={kind} value={copyText} /></div>{/if}
  {#if full || taller}
    <div class="footer">
      {#if lines > 0}<span>{lines} lines</span>{/if}
      <button type="button" aria-expanded={full} onclick={toggleFull}>
        {full ? "Show less" : "Show all"}
        <Icon name="chevron-down" class={full ? "flipped" : ""} />
      </button>
    </div>
  {/if}
</div>

<style>
  .section { --section-bg: var(--bg); position: relative; background: var(--section-bg); scroll-margin-top: 40px; }
  .section + :global(.section) { border-top: 1px solid var(--line); }
  .output { --section-bg: var(--soft); }
  .output.failed { --section-bg: color-mix(in srgb, var(--error) 7%, var(--bg)); }
  .view {
    max-height: calc(20 * 1.5 * var(--code-size) + 20px);
    overflow-y: auto;
  }
  .view::-webkit-scrollbar { width: 8px; }
  .view::-webkit-scrollbar-thumb { border-radius: 4px; background: var(--faint); }
  .full .view { max-height: none; }
  pre { padding: 10px 44px 10px 12px; }
  pre :global(:is(.line.added, .line.removed)) { margin: 0 -44px 0 -12px; padding: 0 44px 0 12px; }
  .copy-corner { position: absolute; top: 6px; right: 10px; line-height: 0; background: var(--section-bg); border-radius: 5px; }
  .footer {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 4px 12px;
    border-top: 1px solid var(--line);
    background: var(--section-bg);
    color: var(--muted);
    font-size: var(--smaller);
  }
  .full .footer { position: sticky; bottom: calc(-1 * var(--transcript-end)); }
  .footer button {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    margin-left: auto;
    margin-right: -6px;
    border: 0;
    padding: 1px 6px;
    color: var(--fg);
  }
  .footer :global(.icon) { width: 11px; height: 11px; }
  .footer :global(.flipped) { transform: rotate(180deg); }
</style>
