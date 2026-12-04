<script lang="ts">
  import { renderMarkdownBlocks } from "../render.ts";
  import type { Text } from "./model.svelte.ts";
  import Stamp from "./Stamp.svelte";

  let { item }: { item: Text } = $props();

  // Each top-level block renders on its own, so a streaming reply only
  // replaces the blocks that changed.
  const blocks = $derived(renderMarkdownBlocks(item.text));
</script>

<div class="reply">
  <Stamp time={item.time} />
  {#each blocks as html, index (index)}{@html html}{/each}
</div>

<style>
  .reply {
    font-family: var(--reply-font);
    font-size: var(--reply-size);
    line-height: 1.65;
    overflow-wrap: anywhere;
  }
  .reply > :global(:first-child:not(time)), .reply > :global(time + *) { margin-top: 0; }
  .reply > :global(:last-child) { margin-bottom: 0; }
  .reply :global(:is(p, ul, ol, blockquote, table)) { margin: 0 0 .7em; }
  .reply :global(:is(ul, ol)) { padding-left: 1.4em; }
  .reply :global(li + li) { margin-top: .2em; }
  .reply :global(:is(h1, h2, h3, h4)) { font-family: var(--sans); line-height: 1.3; margin: 1em 0 .5em; }
  .reply :global(h1) { font-size: 1.3em; }
  .reply :global(h2) { font-size: 1.15em; }
  .reply :global(:is(h3, h4)) { font-size: 1em; }
  .reply :global(a) { color: var(--accent); }
  .reply :global(blockquote) { border-left: 3px solid var(--line); padding-left: 12px; color: var(--muted); }
  .reply :global(hr) { border: 0; border-top: 1px solid var(--line); margin: 1em 0; }
  .reply :global(table) { border-collapse: collapse; font-size: .92em; display: block; overflow-x: auto; }
  .reply :global(:is(th, td)) { border: 1px solid var(--line); padding: 4px 9px; text-align: left; }
  .reply :global(th) { background: var(--soft); font-weight: 600; }
  .reply :global(:not(pre) > code) {
    font-family: var(--mono); font-size: .86em; color: var(--code); background: var(--code-bg);
    padding: 1px 5px; border-radius: 4px;
  }
  :global([data-theme="warm"]) .reply :global(:not(pre) > code) { background: transparent; padding: 0; }
  .reply :global(pre) {
    display: block; background: var(--code-bg); border-radius: 8px; padding: 10px 13px; margin: 6px 0;
    font: var(--code-size)/1.5 var(--mono); white-space: pre; overflow-x: auto;
  }
</style>
