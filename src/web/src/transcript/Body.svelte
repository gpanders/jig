<script lang="ts">
  import Block from "../Block.svelte";
  import type { Part } from "../protocol.ts";
  import { bundleView } from "../render.ts";
  import ArtifactFrame from "./ArtifactFrame.svelte";

  let { parts, interactive = false, heading = "" }: {
    parts: Part[];
    interactive?: boolean;
    heading?: string;
  } = $props();

  const shown = $derived(
    parts.map((part) => ({ title: part.title, view: bundleView(part.bundle ?? {}, interactive, part.file) })).filter((part) => part.view || part.title),
  );
</script>

<!-- The parts sit inside a <pre> for tool output, so the markup has no whitespace between tags. -->
{#each shown as part, index (index)}{#if index > 0}{"\n"}{/if}{#if part.title}<span class="muted">{part.title}</span>{"\n"}{/if}{#if part.view && "frame" in part.view}<ArtifactFrame html={part.view.frame} kind={part.view.kind} caption={part.view.caption} {heading} />{:else if part.view && "html" in part.view}<span class="block">{@html part.view.html}</span>{:else if part.view && "block" in part.view}<span class="block"><Block block={part.view.block} /></span>{:else if part.view && "image" in part.view}<img src={part.view.image} alt={part.view.alt} />{:else if part.view}<span class="block">{part.view.text}</span>{/if}{/each}

<style>
  img {
    max-width: 100%;
    max-height: 40vh;
    display: block;
    border-radius: 6px;
  }
</style>
