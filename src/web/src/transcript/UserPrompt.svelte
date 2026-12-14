<script lang="ts">
  import { usePane } from "../context.ts";
  import { agentNumber } from "../ids.ts";
  import { workspace } from "../stream.ts";
  import Markdown from "./Markdown.svelte";
  import Stamp from "./Stamp.svelte";

  type PromptImage = { media_type: string; data: string };
  type UserPart = { kind: "text"; text: string } | { kind: "image"; image: PromptImage };

  let {
    text,
    images = [],
    from = "",
    time = 0,
    queued = false,
  }: {
    text: string;
    images?: PromptImage[];
    from?: string;
    time?: number;
    queued?: boolean;
  } = $props();

  const pane = usePane();

  function splitUserContent(raw: string, list: PromptImage[]): UserPart[] {
    if (list.length === 0) return raw ? [{ kind: "text", text: raw }] : [];
    const parts: UserPart[] = [];
    const pattern = /\[image #\d+ [^\]]+\]/g;
    let last = 0;
    let imgIndex = 0;
    for (const match of raw.matchAll(pattern)) {
      if (imgIndex >= list.length) break;
      const start = match.index ?? 0;
      let before = raw.slice(last, start);
      if (last > 0) before = before.replace(/^[ \t\r\n]+/, "");
      before = before.replace(/[ \t\r\n]+$/, "");
      if (before) parts.push({ kind: "text", text: before });
      parts.push({ kind: "image", image: list[imgIndex++] });
      last = start + match[0].length;
    }
    let tail = raw.slice(last);
    if (last > 0) tail = tail.replace(/^[ \t\r\n]+/, "");
    if (tail) parts.push({ kind: "text", text: tail });
    while (imgIndex < list.length) {
      parts.push({ kind: "image", image: list[imgIndex++] });
    }
    return parts;
  }
</script>

<div class="user" class:queued>
  {#if time > 0}<Stamp {time} />{/if}
  {#if from}
    <button class="from" title="Show this agent" onclick={() => {
      if (!workspace.focusAgent(from)) workspace.show(pane, from);
    }}
      >From agent {agentNumber(from)}</button
    >
  {/if}
  {#each splitUserContent(text, images) as part, index (index)}
    {#if part.kind === "text"}
      <div class="user-text"><Markdown text={part.text} breaks /></div>
    {:else}
      <img class="prompt-image" src={`data:${part.image.media_type};base64,${part.image.data}`} alt="" />
    {/if}
  {/each}
</div>

<style>
  .user {
    align-self: flex-end;
    max-width: 80%;
    background: var(--soft);
    padding: 8px 13px;
    border-radius: 14px;
    overflow-wrap: anywhere;
  }
  .user.queued {
    opacity: .55;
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
</style>
