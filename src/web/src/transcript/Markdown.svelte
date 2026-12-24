<script lang="ts">
  import { renderMarkdownBlocks } from "../render.ts";

  let { text = "", breaks = false, html }: { text?: string; breaks?: boolean; html?: string } = $props();

  // Each top-level block renders on its own, so streaming text only replaces
  // the blocks that changed. `html` is a page that is already rendered.
  const blocks = $derived(html === undefined ? renderMarkdownBlocks(text, breaks) : [html]);
</script>

<div class="md">
  {#each blocks as html, index (index)}{@html html}{/each}
</div>

<style>
  .md { overflow-wrap: anywhere; }
  .md :global(:is(p, ul, ol, blockquote, table)) { margin: 0 0 var(--md-block-gap, .7em); }
  .md > :global(:first-child) { margin-top: 0; }
  .md > :global(:last-child) { margin-bottom: 0; }
  .md :global(:is(ul, ol)) { padding-left: 1.4em; }
  .md :global(li + li) { margin-top: .2em; }
  .md :global(:is(h1, h2, h3, h4)) { font-family: var(--sans); line-height: 1.3; margin: 1em 0 .5em; }
  .md :global(h1) { font-size: 1.3em; }
  .md :global(h2) { font-size: 1.15em; }
  .md :global(:is(h3, h4)) { font-size: 1em; }
  .md :global(a) { color: var(--accent); }
  .md :global(blockquote) { border-left: 3px solid var(--line); padding-left: 12px; color: var(--muted); }
  .md :global(hr) { border: 0; border-top: 1px solid var(--line); margin: 1em 0; }
  .md :global(table) { border-collapse: collapse; font-size: .92em; display: block; overflow-x: auto; overflow-wrap: normal; }
  .md :global(:is(th, td)) { border: 1px solid var(--line); padding: 4px 9px; text-align: left; }
  .md :global(th) { background: var(--soft); font-weight: 600; }
  .md :global(:not(pre) > code) {
    font-family: var(--mono); font-size: .86em; color: var(--code); background: var(--code-bg);
    padding: 1px 5px; border-radius: 4px;
  }
  :global([data-theme="warm"]) .md :global(:not(pre) > code) { background: transparent; padding: 0; }
  .md :global(pre) {
    display: block; background: var(--code-bg); border-radius: 8px; padding: 10px 13px; margin: 6px 0;
    font: var(--code-size)/1.5 var(--mono); white-space: pre; overflow-x: auto;
  }
</style>
