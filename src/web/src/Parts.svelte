<script lang="ts">
  import type { Snippet } from "svelte";
  import type { Part } from "$protocol";
  import Block from "./Block.svelte";
  import Icon from "./Icon.svelte";
  import type { Folds, PartNode } from "./parts.svelte.ts";
  import Self from "./Parts.svelte";

  let { nodes, folds, content, hideTitle = "" }: {
    nodes: PartNode[];
    folds: Folds;
    /** Draws the bundle of a part. */
    content: Snippet<[Part]>;
    /** A title that is already shown above the parts. */
    hideTitle?: string;
  } = $props();

  const drawn = new Set<string>();

  function toggled(node: PartNode, open: boolean) {
    if (open !== folds.isOpen(node)) folds.set(node, open);
  }

  function draws(node: PartNode): boolean {
    if (folds.isOpen(node)) drawn.add(node.key);
    return drawn.has(node.key);
  }
</script>

{#snippet inner(node: PartNode)}{@render content(node.part)}{#if node.children.length > 0}<div class="nested"><Self nodes={node.children} {folds} {content} /></div>{/if}{/snippet}

<!-- The parts can sit inside a <pre>, so the markup has no whitespace between tags. -->
{#each nodes as node (node.key)}<section class="part" data-part={node.key}>{#if node.foldable && node.part.title}<details open={folds.isOpen(node)} ontoggle={(event) => toggled(node, event.currentTarget.open)}><summary><Icon name="chevron-right" class="fold-arrow" /><Block block={node.part.title} /></summary>{#if draws(node)}<div class="folded">{@render inner(node)}</div>{/if}</details>{:else}{#if node.part.title?.text && node.part.title.text !== hideTitle}<div class="part-title muted"><Block block={node.part.title} /></div>{/if}{@render inner(node)}{/if}</section>{/each}

<style>
  .part { min-width: 0; }
  .part + :global(.part) { margin-top: var(--part-gap, 8px); }
  .part:has(> details) + :global(.part:has(> details)) { margin-top: 0; }
  .part-title { font-size: var(--smaller); font-weight: 500; margin-bottom: 4px; }
  .part-title :global(.block), summary :global(.block) { display: inline; white-space: pre-wrap; overflow-wrap: anywhere; }
  summary { display: flex; align-items: center; gap: 6px; padding: 3px 0; cursor: pointer; list-style: none; font: var(--code-size)/1.5 var(--mono); }
  summary::-webkit-details-marker { display: none; }
  summary :global(.fold-arrow) { width: 11px; height: 11px; flex: none; color: var(--muted); }
  details[open] > summary :global(.fold-arrow) { transform: rotate(90deg); }
  .folded { padding: 4px 0 8px; }
  .nested { padding-left: 16px; margin-top: 4px; }
</style>
