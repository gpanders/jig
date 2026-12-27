<script lang="ts">
  import type { Snippet } from "svelte";
  import { SvelteSet } from "svelte/reactivity";
  import type { Part, PartAction } from "$protocol";
  import Block from "./Block.svelte";
  import { Renders } from "./conversions.svelte.ts";
  import DeferredContent from "./DeferredContent.svelte";
  import Icon from "./Icon.svelte";
  import { type Folds, type PartNode, Tabs } from "./parts.svelte.ts";
  import Self from "./Parts.svelte";

  let { nodes, folds, tabs = new Tabs(), renders = new Renders(), content, hideTitle = "", onAction, onTabSelect }: {
    nodes: PartNode[];
    folds: Folds;
    tabs?: Tabs;
    /** The deferred content of the parts. */
    renders?: Renders;
    /** Draws the bundle of a part. */
    content: Snippet<[Part]>;
    /** A title that is already shown above the parts. */
    hideTitle?: string;
    /** Runs a declarative part action button when clicked. */
    onAction?: (action: PartAction) => void | Promise<unknown>;
    /** Called when the user switches an interactive tab container. */
    onTabSelect?: (containerKey: string, prevChildKey: string | null, nextChildKey: string) => void;
  } = $props();

  const uid = $props.id();
  const drawn = new Set<string>();
  const visitedTabs = new Set<string>();
  const pending = new SvelteSet<string>();

  function domId(prefix: string, key: string, idx: number): string {
    return `${uid}-${prefix}-${idx}-${key.replace(/[^a-zA-Z0-9_-]/g, "_")}`;
  }

  function toggled(node: PartNode, open: boolean) {
    if (open !== folds.isOpen(node)) folds.set(node, open);
  }

  function draws(node: PartNode): boolean {
    if (folds.isOpen(node)) drawn.add(node.key);
    return drawn.has(node.key);
  }

  function drawsTab(childKey: string, isActive: boolean): boolean {
    if (isActive) visitedTabs.add(childKey);
    return visitedTabs.has(childKey);
  }

  $effect(() => {
    if (visitedTabs.size === 0) return;
    const live = new Set<string>();
    const stack = [...nodes];
    while (stack.length > 0) {
      const node = stack.pop()!;
      if (node.part.layout === "tabs") {
        for (const child of node.children) live.add(child.key);
      }
      stack.push(...node.children);
    }
    for (const key of [...visitedTabs]) {
      if (!live.has(key)) visitedTabs.delete(key);
    }
  });

  function selectTab(node: PartNode, childKey: string) {
    const prevKey = tabs.active(node.key, node.children)?.key ?? null;
    if (prevKey === childKey) return;
    tabs.select(node.key, childKey);
    onTabSelect?.(node.key, prevKey, childKey);
  }

  function onTabKeydown(event: KeyboardEvent, node: PartNode, currentIndex: number) {
    const count = node.children.length;
    if (count === 0) return;
    let next = -1;
    if (event.key === "ArrowRight") next = (currentIndex + 1) % count;
    else if (event.key === "ArrowLeft") next = (currentIndex - 1 + count) % count;
    else if (event.key === "Home") next = 0;
    else if (event.key === "End") next = count - 1;
    else return;
    event.preventDefault();
    const target = node.children[next];
    selectTab(node, target.key);
    const list = event.currentTarget as HTMLElement | null;
    const buttons = list?.querySelectorAll<HTMLButtonElement>('[role="tab"]');
    buttons?.[next]?.focus({ preventScroll: true });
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
{#snippet inner(node: PartNode)}{#if node.part.deferred}<DeferredContent partKey={node.key} part={node.part} {renders} {content} />{:else}{@render content(node.part)}{/if}{#if node.part.layout === "tabs" && node.children.length > 0}{@const active = tabs.active(node.key, node.children)}{@const activeIndex = active ? node.children.indexOf(active) : 0}<div class="part-tabs" data-tabs={node.key}><div class="tab-bar" role="tablist" tabindex="-1" onkeydown={(event) => onTabKeydown(event, node, activeIndex)}>{#each node.children as child, idx (child.key)}{@const isActive = active?.key === child.key}{@const tabId = domId("tab", child.key, idx)}{@const panelId = domId("panel", child.key, idx)}<button type="button" role="tab" id={tabId} aria-controls={panelId} class="tab-btn" class:active={isActive} aria-selected={isActive} tabindex={isActive ? 0 : -1} onclick={() => selectTab(node, child.key)}>{#if child.part.title}<Block block={child.part.title} />{:else}Tab {idx + 1}{/if}</button>{/each}</div><div class="tab-panels">{#each node.children as child, idx (child.key)}{@const isActive = active?.key === child.key}{@const tabId = domId("tab", child.key, idx)}{@const panelId = domId("panel", child.key, idx)}{#if drawsTab(child.key, isActive)}<div class="tab-panel" role="tabpanel" id={panelId} aria-labelledby={tabId} data-tab-panel={child.key} hidden={!isActive}>{#if onAction && child.part.actions?.length}<div class="part-actions-row">{@render actionBar(child)}</div>{/if}{@render inner(child)}</div>{/if}{/each}</div></div>{:else if node.children.length > 0}<div class="nested"><Self nodes={node.children} {folds} {tabs} {renders} {content} {onAction} {onTabSelect} /></div>{/if}{/snippet}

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
  .part-tabs {
    display: flex;
    flex-direction: column;
    flex: 1;
    min-width: 0;
    min-height: 0;
  }
  .tab-bar {
    display: flex;
    align-items: center;
    gap: 2px;
    border-bottom: 1px solid var(--line);
    margin-bottom: 10px;
    overflow-x: auto;
    scrollbar-width: none;
    white-space: normal;
  }
  .tab-bar::-webkit-scrollbar { display: none; }
  .tab-btn {
    position: relative;
    display: inline-flex;
    align-items: center;
    gap: 4px;
    padding: 6px 10px;
    border: 0;
    border-radius: 5px 5px 0 0;
    background: transparent;
    color: var(--muted);
    font: 500 var(--smaller)/1.35 var(--sans);
    cursor: pointer;
    white-space: nowrap;
    flex-shrink: 0;
    transition: color 120ms ease, background-color 120ms ease;
  }
  .tab-btn::after {
    content: "";
    position: absolute;
    left: 6px;
    right: 6px;
    bottom: 0;
    height: 2px;
    border-radius: 2px 2px 0 0;
    background: transparent;
    transition: background-color 120ms ease;
  }
  .tab-btn:hover { color: var(--fg); background: var(--hover); }
  .tab-btn:focus-visible { outline: 1px solid var(--accent); outline-offset: -2px; }
  .tab-btn.active { color: var(--fg); font-weight: 600; }
  .tab-btn.active:hover { background: transparent; }
  .tab-btn.active::after { background: var(--accent); }
  .tab-btn :global(.block) { display: inline; }
  .tab-panels {
    display: flex;
    flex-direction: column;
    flex: 1;
    min-width: 0;
    min-height: 0;
  }
  .tab-panel {
    display: flex;
    flex-direction: column;
    flex: 1;
    min-width: 0;
    min-height: 0;
  }
  .tab-panel[hidden] { display: none; }
</style>
