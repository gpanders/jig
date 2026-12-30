<script lang="ts">
  import { untrack, type Snippet } from "svelte";
  import type { AttachmentOccurrence, AttachmentPayload, ByteRange } from "$protocol";
  import { usePane } from "../context.ts";
  import { isValidByteRange, utf8ToUtf16 } from "../footer/paste.ts";
  import Markdown from "./Markdown.svelte";
  import type { User } from "./model.svelte.ts";
  import { shows } from "./shown.ts";
  import Stamp from "./Stamp.svelte";

  type PromptImage = { media_type: string; data: string };
  type UserPart = { kind: "text"; text: string } | { kind: "image"; image: PromptImage };

  let {
    item,
    text,
    images = [],
    occurrences = [],
    payloads = [],
    time = 0,
    queued = false,
    children,
  }: {
    item?: User;
    text: string;
    images?: PromptImage[];
    occurrences?: AttachmentOccurrence[];
    payloads?: AttachmentPayload[];
    time?: number;
    queued?: boolean;
    children?: Snippet;
  } = $props();

  const pane = usePane();
  const arriving = untrack(() => !children && pane.awaitsTranscript);

  function splitUserContent(raw: string, list: PromptImage[], occs: AttachmentOccurrence[], pays: AttachmentPayload[]): UserPart[] {
    if (pays.length === 0) {
      if (list.length === 0) return raw ? [{ kind: "text", text: raw }] : [];
      const parts: UserPart[] = [];
      if (raw) parts.push({ kind: "text", text: raw });
      for (const image of list) parts.push({ kind: "image", image });
      return parts;
    }
    const positioned: { range: ByteRange; image: PromptImage }[] = [];
    const unpositioned: PromptImage[] = [];
    for (const occ of occs) {
      const payload = pays[occ.payload];
      if (!payload) continue;
      const image = "image" in payload
        ? payload.image
        : "reference" in payload && "image" in payload.reference.content
          ? payload.reference.content.image
          : null;
      if (!image) continue;
      if (occ.range && isValidByteRange(raw, occ.range)) {
        positioned.push({ range: occ.range, image });
      } else {
        unpositioned.push(image);
      }
    }
    positioned.sort((a, b) => a.range.start - b.range.start);
    const parts: UserPart[] = [];
    let last = 0;
    for (const entry of positioned) {
      const start = utf8ToUtf16(raw, entry.range.start);
      const end = utf8ToUtf16(raw, entry.range.end);
      if (start < last) continue;
      let before = raw.slice(last, start);
      if (last > 0) before = before.replace(/^[ \t\r\n]+/, "");
      before = before.replace(/[ \t\r\n]+$/, "");
      if (before) parts.push({ kind: "text", text: before });
      parts.push({ kind: "image", image: entry.image });
      last = end;
    }
    let tail = raw.slice(last);
    if (last > 0) tail = tail.replace(/^[ \t\r\n]+/, "");
    if (tail) parts.push({ kind: "text", text: tail });
    for (const image of unpositioned) parts.push({ kind: "image", image });
    return parts;
  }
</script>

<div class="user" use:shows={item} class:queued class:arriving onanimationend={() => arriving && pane.transcriptShown()}>
  {#if time > 0}<Stamp {time} />{/if}
  {#each splitUserContent(text, images, occurrences, payloads) as part, index (index)}
    {#if part.kind === "text"}
      <div class="user-text"><Markdown text={part.text} breaks /></div>
    {:else}
      <img class="prompt-image" src={`data:${part.image.media_type};base64,${part.image.data}`} alt="" />
    {/if}
  {/each}
  {@render children?.()}
</div>

<style>
  .user {
    align-self: flex-end;
    max-width: 80%;
    --section-bg: var(--soft);
    background: var(--section-bg);
    padding: 8px 13px;
    border-radius: 14px;
    overflow-wrap: anywhere;
  }
  .user.queued {
    opacity: .55;
  }
  @media (prefers-reduced-motion: no-preference) {
    .arriving { animation: arrive .3s ease-out; }
  }
  @keyframes arrive { from { opacity: 0; filter: blur(3px); } }
  .user-text {
    overflow-wrap: anywhere;
    --md-block-gap: .45em;
  }
  .user-text :global(jig-diagram) { width: 100vw; max-width: 100%; }
  .prompt-image {
    max-width: 100%;
    max-height: 40vh;
    display: block;
    margin-top: 8px;
    border-radius: 6px;
  }
</style>
