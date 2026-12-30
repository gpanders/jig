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

  let { payloads = [] }: { payloads?: AttachmentPayload[] } = $props();

  const refs = $derived.by(() => {
    const rows: { ref: ResolvedReference; key: number }[] = [];
    payloads.forEach((payload, key) => {
      if ("reference" in payload) rows.push({ ref: payload.reference, key });
      if ("paste" in payload) {
        rows.push({
          key,
          ref: {
            provider: "paste", value: "", display: "Paste", content: { text: payload.paste },
            mime: null, icon: null, summary: null, body: [], file: null, path_only: false,
          },
        });
      }
    });
    return rows;
  });

  const opened = new SvelteSet<number>();
  const rawMode = new SvelteSet<number>();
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
    if (isOpen) opened.add(key);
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
    const { media_type, data } = ref.content.image;
    return `${media_type} (${decodedImageBytes(data)} bytes)`;
  }

</script>

{#if refs.length > 0}
  <div class="user-attachments">
    {#each refs as { ref, key } (key)}
      {@const isRaw = rawMode.has(key)}
      {@const rawText = rawTextOf(ref)}
      {@const summary = ref.summary}
      {@const hasIcon = Boolean(ref.icon && resolveIcon(ref.icon, app.options.icons))}
      <details class="user-attachment" ontoggle={(event) => toggleOpen(key, event.currentTarget.open)}>
        <summary>
          <Icon name="chevron-right" class="chevron" />
          {#if hasIcon && ref.icon}
            <Icon name={ref.icon} class="att-icon" />
          {/if}
          <span class="att-display">{ref.display}</span>
          {#if ref.path_only}
            <span class="att-badge">Path only</span>
          {/if}
          {#if summary}
            <span class="att-summary"><Block block={summary} /></span>
          {/if}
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
              <CopyButton label="raw content" value={rawText} />
            </div>
            {#if isRaw}
              <pre class="att-raw">{rawText}</pre>
            {:else if "image" in ref.content}
              <img
                class="att-image"
                src={`data:${ref.content.image.media_type};base64,${ref.content.image.data}`}
                alt={ref.display}
              />
              {#if ref.body && ref.body.length > 0}
                <div class="att-body"><pre><Body parts={ref.body} folds={foldsFor(key)} tabs={tabsFor(key)} /></pre></div>
              {/if}
            {:else if ref.body && ref.body.length > 0}
              <div class="att-body"><pre><Body parts={ref.body} folds={foldsFor(key)} tabs={tabsFor(key)} /></pre></div>
            {:else}
              <div class="att-body"><pre><Body parts={[{ file: ref.file ?? null, bundle: { [ref.mime || "text/plain"]: ref.content.text } }]} folds={foldsFor(key)} tabs={tabsFor(key)} /></pre></div>
            {/if}
          </div>
        {/if}
      </details>
    {/each}
  </div>
{/if}

<style>
  .user-attachments {
    margin-top: 6px;
    display: flex;
    flex-direction: column;
    gap: 4px;
    border-top: 1px solid color-mix(in srgb, var(--line) 75%, transparent);
    padding-top: 6px;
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
  .user-attachment[open] > summary :global(.chevron) { transform: rotate(90deg); }
  .user-attachment > summary :global(.att-icon) {
    width: 13px;
    height: 13px;
    color: var(--muted);
    flex-shrink: 0;
  }
  .att-display {
    color: var(--accent);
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
    padding: 6px 8px 8px;
    display: flex;
    flex-direction: column;
    gap: 6px;
  }
  .att-bar {
    display: flex;
    align-items: center;
    gap: 6px;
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
    color: var(--accent);
    border-color: var(--accent);
  }
  .att-raw, .att-body > pre {
    font: var(--code-size)/1.5 var(--mono);
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    max-height: 36vh;
    overflow-y: auto;
    margin: 0;
  }
  .att-image {
    max-width: 100%;
    max-height: var(--image-height);
    border-radius: 6px;
    display: block;
  }
</style>
