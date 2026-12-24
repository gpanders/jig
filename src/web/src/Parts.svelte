<script lang="ts">
  import type { Snippet } from "svelte";
  import { SvelteSet } from "svelte/reactivity";
  import type { Part, PartAction } from "$protocol";
  import Block from "./Block.svelte";
  import Icon from "./Icon.svelte";
  import type { Folds, PartNode } from "./parts.svelte.ts";
  import Self from "./Parts.svelte";

  let { nodes, folds, content, hideTitle = "", onAction }: {
    nodes: PartNode[];
    folds: Folds;
    /** Draws the bundle of a part. */
    content: Snippet<[Part]>;
    /** A title that is already shown above the parts. */
    hideTitle?: string;
    /** Runs a declarative part action button when clicked. */
    onAction?: (action: PartAction) => void | Promise<unknown>;
  } = $props();

  const drawn = new Set<string>();
  const pending = new SvelteSet<string>();

  function toggled(node: PartNode, open: boolean) {
    if (open !== folds.isOpen(node)) folds.set(node, open);
  }

  function draws(node: PartNode): boolean {
    if (folds.isOpen(node)) drawn.add(node.key);
    return drawn.has(node.key);
  }

  async function trigger(event: MouseEvent, nodeKey: string, index: number, action: PartAction) {
    event.preventDefault();
    event.stopPropagation();
    if (!onAction) return;
    const key = `${nodeKey}:${index}`;
    if (pending.has(key)) return;
    pending.add(key);
    try {
      await onAction(action);
    } finally {
      pending.delete(key);
    }
  }
</script>

{#snippet actionBar(node: PartNode)}{#if onAction && node.part.actions?.length}<span class="part-actions">{#each node.part.actions as action, idx (`${node.key}:${idx}`)}{@const busy = pending.has(`${node.key}:${idx}`)}<button type="button" class="part-action" disabled={busy} title={action.label && action.label !== action.name ? `${action.label} (${action.name})` : action.name} onclick={(event) => trigger(event, node.key, idx, action)}>{#if action.icon}<Icon name={action.icon} class="part-action-icon" />{/if}<span>{action.label || action.name}</span></button>{/each}</span>{/if}{/snippet}
{#snippet inner(node: PartNode)}{@render content(node.part)}{#if node.children.length > 0}<div class="nested"><Self nodes={node.children} {folds} {content} {onAction} /></div>{/if}{/snippet}

<!-- The parts can sit inside a <pre>, so the markup has no whitespace between tags. -->
{#each nodes as node (node.key)}<section class="part" data-part={node.key}>{#if node.foldable && node.part.title}<details open={folds.isOpen(node)} ontoggle={(event) => toggled(node, event.currentTarget.open)}><summary><Icon name="chevron-right" class="fold-arrow" /><Block block={node.part.title} />{@render actionBar(node)}</summary>{#if draws(node)}<div class="folded">{@render inner(node)}</div>{/if}</details>{:else}{#if node.part.title?.text && node.part.title.text !== hideTitle}<div class="part-title muted"><span class="part-title-text"><Block block={node.part.title} /></span>{@render actionBar(node)}</div>{:else if onAction && node.part.actions?.length}<div class="part-actions-row">{@render actionBar(node)}</div>{/if}{@render inner(node)}{/if}</section>{/each}

<style>
  .part { min-width: 0; }
  .part + :global(.part) { margin-top: var(--part-gap, 8px); }
  .part:has(> details) + :global(.part:has(> details)) { margin-top: 0; }
  .part-title { display: flex; align-items: center; gap: 6px; font-size: var(--smaller); font-weight: 500; margin-bottom: 4px; }
  .part-title-text { min-width: 0; }
  .part-title :global(.block), summary :global(.block) { display: inline; white-space: pre-wrap; overflow-wrap: anywhere; }
  summary { display: flex; align-items: center; gap: 6px; padding: 3px 0; cursor: pointer; list-style: none; font: var(--code-size)/1.5 var(--mono); }
  summary::-webkit-details-marker { display: none; }
  summary :global(.fold-arrow) { width: 11px; height: 11px; flex: none; color: var(--muted); }
  details[open] > summary :global(.fold-arrow) { transform: rotate(90deg); }
  .part-actions { margin-left: auto; display: inline-flex; flex-wrap: wrap; justify-content: flex-end; align-items: center; gap: 4px; flex-shrink: 0; }
  .part-actions-row { display: flex; align-items: center; gap: 4px; margin-bottom: 4px; }
  .part-actions-row .part-actions { margin-left: 0; justify-content: flex-start; }
  .part-action {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    padding: 1px 7px;
    border: 1px solid var(--line);
    border-radius: 4px;
    background: transparent;
    color: var(--muted);
    font: var(--smaller)/1.35 var(--sans);
    cursor: pointer;
    white-space: nowrap;
  }
  .part-action:hover:not(:disabled) { color: var(--fg); border-color: var(--accent); background: var(--hover, transparent); }
  .part-action:disabled { opacity: 0.55; cursor: default; }
  .part-action :global(.part-action-icon) { width: 12px; height: 12px; flex: none; }
  .folded { padding: 4px 0 8px; }
  .nested { padding-left: 16px; margin-top: 4px; }
</style>
