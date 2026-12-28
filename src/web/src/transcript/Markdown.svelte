<script lang="ts">
  import { usePane } from "../context.ts";
  import type { Diagram } from "../diagram.ts";
  import { createBlockRenderer } from "../render.ts";
  import { app } from "../state.svelte.ts";

  let { text = "", breaks = false, complete = true, html, rendered }: {
    text?: string;
    breaks?: boolean;
    /** Whether no more text follows. */
    complete?: boolean;
    /** Shows this HTML in place of `text`. It can be used outside a pane. */
    html?: string;
    /** Called after each change to the content. */
    rendered?: (root: HTMLElement) => void;
  } = $props();

  let root: HTMLElement;

  const render = createBlockRenderer();
  // svelte-ignore state_referenced_locally
  const pane = html === undefined ? usePane() : null;
  const conversions = $derived(pane?.connection.conversions);
  const blocks = $derived(html === undefined ? render(text, breaks, conversions?.languages) : [html]);

  $effect(() => {
    void blocks;
    const { colors } = app;
    if (!pane || !conversions || conversions.languages.size === 0 || !colors) return;
    const source = { conversions, generation: conversions.generation, agent: pane.agent || pane.connection.root, colors, complete };
    for (const diagram of root.querySelectorAll<Diagram>("jig-diagram[lang]")) diagram.convert(source);
  });

  $effect(() => {
    void blocks;
    rendered?.(root);
  });
</script>

<div class="md" bind:this={root}>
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
  .md :global(:is(th, td)) { border-bottom: 1px solid var(--line); padding: 5px 12px 5px 0; text-align: left; }
  .md :global(tr:last-child td) { border-bottom: 0; }
  .md :global(img) { max-width: 100%; }
  .md :global([align="center"]) { text-align: center; }
  .md :global([align="right"]) { text-align: right; }
  .md :global(th) { font-size: .88em; font-weight: 600; color: var(--muted); padding-top: 2px; padding-bottom: 6px; }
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
