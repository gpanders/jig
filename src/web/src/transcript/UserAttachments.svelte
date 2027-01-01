<script lang="ts">
  import { SvelteSet } from "svelte/reactivity";
  import type { AttachmentPayload, ResolvedReference } from "$protocol";
  import Block from "../Block.svelte";
  import CopyButton from "../CopyButton.svelte";
  import Icon from "../Icon.svelte";
  import { resolveIcon } from "../icons.ts";
  import { Folds, Tabs } from "../parts.svelte.ts";
  import { app } from "../state.svelte.ts";
  import Body from "./Body.svelte";
  import Region from "./Region.svelte";
  import { partsText } from "./model.svelte.ts";

  let { payloads = [] }: { payloads?: AttachmentPayload[] } = $props();

  const refs = $derived.by(() => {
    const rows: { ref: ResolvedReference; key: number }[] = [];
    payloads.forEach((payload, key) => {
      if ("reference" in payload && payload.reference.presentation !== false) rows.push({ ref: payload.reference, key });
      if ("paste" in payload) {
        rows.push({
          key,
          ref: {
            provider: "paste", value: "", display: "Paste", content: { text: payload.paste },
            mime: null, icon: null, file: null, path_only: false,
          },
        });
      }
    });
    return rows;
  });

  const opened = new SvelteSet<number>();
  const openSet = new SvelteSet<number>();
  const rawMode = new SvelteSet<number>();
  const fullByKey = $state<Record<number, boolean>>({});
  const foldsByKey = new Map<number, Folds>();
  const tabsByKey = new Map<number, Tabs>();

  function foldsFor(key: number): Folds {
    let folds = foldsByKey.get(key);
    if (!folds) {
      folds = new Folds();
      foldsByKey.set(key, folds);
    }
    return folds;
  }

  function tabsFor(key: number): Tabs {
    let tabs = tabsByKey.get(key);
    if (!tabs) {
      tabs = new Tabs();
      tabsByKey.set(key, tabs);
    }
    return tabs;
  }

  function toggleOpen(key: number, isOpen: boolean) {
    if (isOpen) {
      if (fullByKey[key] === undefined) fullByKey[key] = false;
      opened.add(key);
      openSet.add(key);
    } else {
      openSet.delete(key);
    }
  }

  function toggleRaw(key: number) {
    if (rawMode.has(key)) rawMode.delete(key);
    else rawMode.add(key);
  }

  function decodedImageBytes(b64: string): number {
    const clean = b64.replace(/=+$/, "");
    return Math.floor((clean.length * 3) / 4);
  }

  function rawTextOf(ref: ResolvedReference): string {
    if ("text" in ref.content) return ref.content.text;
    if ("json" in ref.content) return JSON.stringify(ref.content.json);
    if ("sequence" in ref.content) return ref.content.sequence.map(item =>
      "text" in item ? item.text : `[${item.image.media_type}]`).join("");
    const { media_type, data } = ref.content.image;
    return `${media_type} (${decodedImageBytes(data)} bytes)`;
  }
</script>

{#if refs.length > 0}
  <div class="user-attachments">
    {#each refs as { ref, key } (key)}
      {@const isRaw = rawMode.has(key)}
      {@const isOpen = openSet.has(key)}
      {@const rawText = rawTextOf(ref)}
      {@const shown = ref.presentation || {}}
      {@const icon = shown.icon ?? ref.icon}
      {@const summary = shown.summary ?? ref.summary}
      {@const parts = isRaw ? [] : (shown.body ?? ref.body ?? [])}
      {@const image = !isRaw && "image" in ref.content ? ref.content.image : null}
      {@const hasIcon = Boolean(icon && resolveIcon(icon, app.options.icons))}
      <details class="user-attachment" ontoggle={(event) => toggleOpen(key, event.currentTarget.open)}>
        <summary>
          {#if hasIcon && icon}
            <Icon name={icon} class="att-icon" />
          {/if}
          <span class="att-display">{ref.display}</span>
          {#if ref.path_only}
            <span class="att-badge">Path only</span>
          {/if}
          {#if summary}
            <span class="att-summary"><Block block={summary} /></span>
          {/if}
          <Icon name={isOpen ? "chevron-down" : "chevron-right"} class="chevron" />
        </summary>
        {#if opened.has(key)}
          <div class="att-panel">
            <div class="att-bar">
              <button
                type="button"
                class="att-raw-toggle"
                aria-pressed={isRaw}
                onclick={() => toggleRaw(key)}
              >{isRaw ? "Formatted" : "Raw"}</button>
            </div>
            {#if image}
              <div class="att-image-wrap">
                <CopyButton label="raw content" value={rawText} />
                <img
                  class="att-image"
                  src={`data:${image.media_type};base64,${image.data}`}
                  alt={ref.display}
                />
              </div>
            {/if}
            {#if !image || parts.length > 0}
              <Region kind="output" text={parts.length ? partsText(parts) : rawText} copyText={rawText} {parts} follow={false} bind:full={fullByKey[key]}>{#if isRaw}{rawText}{:else if parts.length > 0}<Body {parts} folds={foldsFor(key)} tabs={tabsFor(key)} />{:else}<Body parts={[{ file: ref.path_only ? null : (ref.file ?? null), bundle: { [ref.mime || "text/plain"]: rawText } }]} folds={foldsFor(key)} tabs={tabsFor(key)} />{/if}</Region>
            {/if}
          </div>
        {/if}
      </details>
    {/each}
  </div>
{/if}

<style>
  .user-attachments {
    margin-top: 8px;
    display: flex;
    flex-direction: column;
    gap: 4px;
    border-top: 1px solid color-mix(in srgb, var(--line) 75%, transparent);
    padding-top: 8px;
  }
  .user-attachment {
    border: 1px solid var(--line);
    border-radius: 8px;
    background: var(--bg);
    overflow: hidden;
  }
  .user-attachment > summary {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 5px 8px;
    cursor: pointer;
    list-style: none;
    font-size: var(--smaller);
    min-width: 0;
  }
  .user-attachment > summary::-webkit-details-marker { display: none; }
  .user-attachment > summary :global(.chevron) {
    width: 11px;
    height: 11px;
    color: var(--muted);
    flex-shrink: 0;
  }
  .user-attachment > summary :global(.att-icon) {
    width: 13px;
    height: 13px;
    color: var(--muted);
    flex-shrink: 0;
  }
  .att-display {
    color: var(--reference);
    font-weight: 500;
    font-family: var(--mono);
    font-size: var(--tiny);
    flex-shrink: 0;
    max-width: 100%;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .att-badge {
    font-size: var(--tiny);
    color: var(--warning);
    border: 1px solid color-mix(in srgb, var(--warning) 45%, transparent);
    border-radius: 999px;
    padding: 0 6px;
    flex-shrink: 0;
  }
  .att-summary {
    color: var(--muted);
    font-size: var(--tiny);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    min-width: 0;
  }
  .att-summary :global(.block) { display: inline; }
  .att-panel {
    border-top: 1px solid var(--line);
    display: flex;
    flex-direction: column;
  }
  .att-bar {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 5px 8px;
    border-bottom: 1px solid var(--line);
  }
  .att-raw-toggle {
    font-size: var(--tiny);
    padding: 1px 7px;
    border-radius: 5px;
    border: 1px solid var(--line);
    color: var(--muted);
    background: transparent;
  }
  .att-raw-toggle[aria-pressed="true"] {
    color: var(--reference);
    border-color: var(--reference);
  }
  .att-image-wrap {
    padding: 8px;
    display: flex;
    flex-direction: column;
    align-items: flex-start;
    gap: 6px;
  }
  .att-image {
    max-width: 100%;
    max-height: var(--image-height);
    border-radius: 6px;
    display: block;
  }
</style>
