<script lang="ts">
  import Block from "../Block.svelte";
  import Icon from "../Icon.svelte";
  import { linkifyParts } from "../links.ts";
  import type { Block as ProtocolBlock } from "$protocol";
  import { app } from "../state.svelte.ts";
  import AgentMessage from "./AgentMessage.svelte";
  import Body from "./Body.svelte";
  import Markdown from "./Markdown.svelte";
  import type { Item } from "./model.svelte.ts";
  import Reply from "./Reply.svelte";
  import { shows } from "./shown.ts";
  import Stamp from "./Stamp.svelte";
  import ToolCall from "./ToolCall.svelte";
  import ToolGroup from "./ToolGroup.svelte";
  import UserPrompt from "./UserPrompt.svelte";

  let { item }: { item: Item } = $props();
</script>

{#if item.kind === "user"}
  {#if item.from}
    <AgentMessage {item} />
  {:else}
    <UserPrompt {item} text={item.text} images={item.images} occurrences={item.occurrences} payloads={item.payloads} time={item.time} />
  {/if}
{:else if item.kind === "assistant"}
  <Reply {item} />
{:else if item.kind === "thinking"}
  {#if app.options.thinking !== "hidden" && item.text.trim().length > 0}
    <details class="thinking" use:shows={item} bind:open={item.open}>
      <summary>
        <span>Thinking...</span>
        <Icon name={item.open ? "chevron-down" : "chevron-right"} class="chevron" />
      </summary>
      <div class="thinking-body"><Markdown text={item.text} complete={item.complete} /></div>
    </details>
  {/if}
{:else if item.kind === "tool"}
  <ToolCall tool={item} />
{:else if item.kind === "group"}
  <ToolGroup group={item} />
{:else if item.kind === "notice"}
  {@const md = typeof item.content["text/markdown"] === "string" ? item.content["text/markdown"] : null}
  {@const segs = (item.content["application/vnd.jig.segments+json"] as ProtocolBlock | undefined) ?? null}
  {#if md}
    <div class="notice {item.level} md" use:shows={item}><Markdown text={md} breaks /></div>
  {:else if segs && segs.runs.length > 0}
    <div class="notice {item.level}" use:shows={item}><Block block={segs} /></div>
  {:else}
    <div class="notice {item.level}" use:shows={item}>
      {#each linkifyParts(item.text) as part, index (index)}{#if part.href}<a
            href={part.href}
            target="_blank"
            rel="noopener noreferrer">{part.text}</a
          >{:else}{part.text}{/if}{/each}
    </div>
  {/if}
{:else if item.kind === "divider"}
  <div class="divider" use:shows={item}>{item.text}</div>
{:else if item.kind === "gap"}
  <div class="gap" class:failed={item.failed} style:height="{item.height}px" use:shows={item}>
    <span>{item.failed ? "This part of the transcript did not load" : "Loading..."}</span>
  </div>
{:else if item.kind === "display"}
  {@const title = item.parts.find((p) => p.title?.text)?.title?.text ?? "Display"}
  <details class="display" use:shows={item} bind:open={item.open}>
    <summary>
      <span class="display-title">{title}</span>
      <Stamp time={item.time} />
    </summary>
    <div class="display-body">
      <Body parts={item.parts} folds={item.folds} tabs={item.tabs} interactive heading={title} />
    </div>
  </details>
{:else if item.kind === "post"}
  {@const newline = item.text.indexOf("\n")}
  {@const rest = newline >= 0 ? item.text.slice(newline + 1).replace(/^[\r\n]+/, "") : ""}
  {#if rest}
    <details class="post" use:shows={item} bind:open={item.open}>
      <summary>
        <span>{item.label}: {item.text.slice(0, newline).replace(/\r$/, "")}</span>
        <Icon name={item.open ? "chevron-down" : "chevron-right"} class="chevron" />
      </summary>
      <div class="rest">{rest}</div>
    </details>
  {:else}
    <div class="post" use:shows={item}>{item.label}: {item.text}</div>
  {/if}
{/if}

<style>
  .thinking { color: var(--muted); font-style: italic; overflow-wrap: anywhere; }
  .thinking > summary {
    width: fit-content;
    cursor: pointer;
    font-style: normal;
    font-size: var(--small);
    display: flex;
    align-items: center;
    gap: 6px;
    list-style: none;
  }
  .thinking > summary::-webkit-details-marker { display: none; }
  .thinking-body { margin-top: 4px; }
  .thinking-body :global(code), .thinking-body :global(pre) { font-style: normal; }
  .notice { color: var(--muted); font-size: var(--small); white-space: pre-wrap; overflow-wrap: anywhere; }
  .notice.md { white-space: normal; }
  .notice.md :global(p) { margin: 0; }
  .notice.md :global(p + p) { margin-top: 4px; }
  .notice a, .notice.md :global(a) {
    color: var(--accent);
    text-decoration: underline;
    text-underline-offset: 2px;
    overflow-wrap: anywhere;
  }
  .notice.err { color: var(--error); }
  .notice.warning { color: var(--warning); }
  .post { color: var(--hint); font-size: var(--small); overflow-wrap: anywhere; }
  .post > summary {
    width: fit-content;
    max-width: 100%;
    cursor: pointer;
    display: flex;
    align-items: center;
    gap: 6px;
    list-style: none;
  }
  .post > summary::-webkit-details-marker { display: none; }
  .display {
    border: 1px solid var(--line);
    border-radius: 10px;
    padding: 8px 12px;
    background: var(--bg);
    width: 100%;
    box-sizing: border-box;
  }
  .display > summary {
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    font-size: var(--small);
    color: var(--muted);
    list-style: none;
  }
  .display > summary::-webkit-details-marker { display: none; }
  .display-title { font-weight: 500; color: var(--fg); }
  .display-body { margin-top: 8px; display: flex; flex-direction: column; gap: 8px; }
  .display-body :global(.block) {
    display: block;
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    font: var(--code-size)/1.5 var(--mono);
  }
  .gap { flex: none; color: var(--hint); font-size: var(--small); text-align: center; }
  .gap > span { position: sticky; top: 45%; }
  .rest { margin-top: 4px; color: var(--muted); white-space: pre-wrap; }
  .divider { display: flex; align-items: center; gap: 10px; color: var(--muted); font-size: var(--smaller); }
  .divider::before, .divider::after { content: ""; flex: 1; border-top: 1px solid var(--line); }
</style>
