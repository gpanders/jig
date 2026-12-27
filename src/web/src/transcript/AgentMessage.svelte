<script lang="ts">
  import { usePane } from "../context.ts";
  import Icon from "../Icon.svelte";
  import { resolveIcon } from "../icons.ts";
  import { agentNumber } from "../ids.ts";
  import { app } from "../state.svelte.ts";
  import { workspace } from "../stream.ts";
  import Markdown from "./Markdown.svelte";
  import type { User } from "./model.svelte.ts";
  import { shows } from "./shown.ts";
  import Stamp from "./Stamp.svelte";

  let { item }: { item: User } = $props();

  const pane = usePane();
  const number = $derived(agentNumber(item.from));
  const openLabel = $derived(`Open agent ${number}`);
  const chevron = $derived(item.open ? "chevron-down" : "chevron-right");

  function openSender() {
    if (!workspace.focusAgent(item.from)) workspace.show(pane, item.from);
  }
</script>

<div class="agent-message" use:shows={item}>
  <div class="row">
    <button type="button" class="toggle" aria-expanded={item.open} onclick={() => (item.open = !item.open)}>
      <span class="sender">From agent {number}</span>
      {#if resolveIcon(chevron, app.options.icons)}
        <Icon name={chevron} class="chevron" />
      {:else}
        <span aria-hidden="true">{item.open ? "▾" : "▸"}</span>
      {/if}
    </button>
    <button type="button" class="open" aria-label={openLabel} title={openLabel} onclick={openSender}>
      {#if resolveIcon("open", app.options.icons)}
        <Icon name="open" />
      {:else}
        <span aria-hidden="true">↗</span>
      {/if}
    </button>
    <Stamp time={item.time} />
  </div>
  {#if item.open}
    <div class="body"><Markdown text={item.text} breaks /></div>
  {/if}
</div>

<style>
  .agent-message { min-width: 0; }
  .row { display: flex; gap: 4px; align-items: center; }
  button { border: 0; border-radius: 6px; color: var(--muted); font-size: var(--small); }
  button:hover { color: var(--fg); }
  .toggle {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    min-width: 0;
    padding: 3px 8px;
    margin-left: -8px;
    text-align: left;
  }
  .sender { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .open { flex-shrink: 0; display: inline-flex; align-items: center; padding: 3px 6px; }
  .body {
    margin-top: 6px;
    padding: 10px 14px;
    --section-bg: var(--soft);
    background: var(--section-bg);
    border: 1px solid var(--line);
    border-left: 3px solid var(--accent);
    border-radius: 8px;
    overflow-wrap: anywhere;
    --md-block-gap: .45em;
    --code-bg: var(--bg);
  }
  .body :global(.md > :last-child) { margin-bottom: 0; }
</style>
