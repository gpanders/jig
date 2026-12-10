<script lang="ts">
  import Block from "../Block.svelte";
  import { usePane } from "../context.ts";
  import { agentNumber } from "../ids.ts";
  import { linkifyParts } from "../links.ts";
  import type { Block as ProtocolBlock } from "../protocol.ts";
  import { app } from "../state.svelte.ts";
  import { workspace } from "../stream.ts";
  import Body from "./Body.svelte";
  import Markdown from "./Markdown.svelte";
  import type { Item } from "./model.svelte.ts";
  import Reply from "./Reply.svelte";
  import Stamp from "./Stamp.svelte";
  import ToolCall from "./ToolCall.svelte";
  import ToolGroup from "./ToolGroup.svelte";

  let { item }: { item: Item } = $props();
  const pane = usePane();

  type UserPart = { kind: "text"; text: string } | { kind: "image"; image: { media_type: string; data: string } };

  function splitUserContent(text: string, images: { media_type: string; data: string }[]): UserPart[] {
    if (images.length === 0) return text ? [{ kind: "text", text }] : [];
    const parts: UserPart[] = [];
    const pattern = /\[image #\d+ [^\]]+\]/g;
    let last = 0;
    let imgIndex = 0;
    for (const match of text.matchAll(pattern)) {
      if (imgIndex >= images.length) break;
      const start = match.index ?? 0;
      let before = text.slice(last, start);
      if (last > 0) before = before.replace(/^[ \t\r\n]+/, "");
      before = before.replace(/[ \t\r\n]+$/, "");
      if (before) parts.push({ kind: "text", text: before });
      parts.push({ kind: "image", image: images[imgIndex++] });
      last = start + match[0].length;
    }
    let tail = text.slice(last);
    if (last > 0) tail = tail.replace(/^[ \t\r\n]+/, "");
    if (tail) parts.push({ kind: "text", text: tail });
    while (imgIndex < images.length) {
      parts.push({ kind: "image", image: images[imgIndex++] });
    }
    return parts;
  }
</script>

{#if item.kind === "user"}
  <div class="user">
    <Stamp time={item.time} />
    {#if item.from}
      <button class="from" title="Show this agent" onclick={() => workspace.show(pane, item.from)}
        >From agent {agentNumber(item.from)}</button
      >
    {/if}
    {#each splitUserContent(item.text, item.images) as part, index (index)}
      {#if part.kind === "text"}
        <div class="user-text"><Markdown text={part.text} breaks /></div>
      {:else}
        <img class="prompt-image" src={`data:${part.image.media_type};base64,${part.image.data}`} alt="" />
      {/if}
    {/each}
  </div>
{:else if item.kind === "assistant"}
  <Reply {item} />
{:else if item.kind === "thinking"}
  {#if app.options.thinking !== "hidden"}
    <details class="thinking" bind:open={item.open}>
      <summary>Thinking...</summary>
      <div class="thinking-body"><Markdown text={item.text} /></div>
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
    <div class="notice {item.level} md"><Markdown text={md} breaks /></div>
  {:else if segs && segs.runs.length > 0}
    <div class="notice {item.level}"><Block block={segs} /></div>
  {:else}
    <div class="notice {item.level}">
      {#each linkifyParts(item.text) as part, index (index)}{#if part.href}<a
            href={part.href}
            target="_blank"
            rel="noopener noreferrer">{part.text}</a
          >{:else}{part.text}{/if}{/each}
    </div>
  {/if}
{:else if item.kind === "divider"}
  <div class="divider">{item.text}</div>
{:else if item.kind === "display"}
  {@const title = item.parts.find((p) => p.title)?.title ?? "Display"}
  {@const bodyParts = item.parts.length === 1 && item.parts[0].title ? [{ ...item.parts[0], title: null }] : item.parts}
  <details class="display" bind:open={item.open}>
    <summary>
      <span class="display-title">{title}</span>
      <Stamp time={item.time} />
    </summary>
    <div class="display-body">
      <Body parts={bodyParts} interactive heading={title} />
    </div>
  </details>
{:else if item.kind === "event"}
  {@const newline = item.text.indexOf("\n")}
  {@const rest = newline >= 0 ? item.text.slice(newline + 1).replace(/^[\r\n]+/, "") : ""}
  {#if item.body.length > 0 || rest}
    <details class="event">
      <summary>{item.source}: {(newline >= 0 ? item.text.slice(0, newline) : item.text).replace(/\r$/, "")}</summary>
      {#if item.body.length > 0}
        <pre class="rich"><Body parts={item.body} /></pre>
      {:else}
        <div class="rest">{rest}</div>
      {/if}
    </details>
  {:else}
    <div class="event">{item.source}: {item.text}</div>
  {/if}
{/if}

<style>
  .user {
    align-self: flex-end;
    max-width: 80%;
    background: var(--soft);
    padding: 8px 13px;
    border-radius: 14px;
    overflow-wrap: anywhere;
  }
  .user-text {
    overflow-wrap: anywhere;
  }
  .user-text :global(.md :is(p, ul, ol, blockquote, table)) { margin-bottom: .45em; }
  .prompt-image {
    max-width: 100%;
    max-height: 40vh;
    display: block;
    margin-top: 8px;
    border-radius: 6px;
  }
  .from {
    display: block;
    border: 0;
    padding: 0;
    margin-bottom: 4px;
    background: none;
    color: var(--muted);
    font-size: var(--smaller);
    text-decoration: underline;
    cursor: pointer;
  }
  .thinking { color: var(--muted); font-style: italic; overflow-wrap: anywhere; }
  .thinking > summary { cursor: pointer; font-style: normal; font-size: var(--small); }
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
  .event { color: var(--hint); font-size: var(--small); overflow-wrap: anywhere; }
  .event > summary { cursor: pointer; }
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
  .rest { margin-top: 4px; color: var(--muted); white-space: pre-wrap; }
  .rich { margin-top: 4px; color: var(--fg); border: 1px solid var(--line); border-radius: 8px; padding: 6px 10px; }
  .divider { display: flex; align-items: center; gap: 10px; color: var(--muted); font-size: var(--smaller); }
  .divider::before, .divider::after { content: ""; flex: 1; border-top: 1px solid var(--line); }
</style>
