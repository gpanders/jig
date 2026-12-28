<script lang="ts">
  import Block from "../Block.svelte";
  import { usePane } from "../context.ts";
  import PartInputBar from "../PartInputBar.svelte";
  import Parts from "../Parts.svelte";
  import type { Part, PartAction } from "$protocol";
  import { type Folds, type Tabs, partTree } from "../parts.svelte.ts";
  import { type PartInput, bundleView } from "../render.ts";
  import ArtifactFrame from "./ArtifactFrame.svelte";
  import Markdown from "./Markdown.svelte";

  let { parts, folds, tabs, interactive = false, heading = "" }: {
    parts: Part[];
    folds: Folds;
    tabs?: Tabs;
    interactive?: boolean;
    heading?: string;
  } = $props();

  const pane = usePane();
  const nodes = $derived(partTree(parts));

  function runAction(action: PartAction) {
    return pane.runPartAction(action.name, action.args);
  }

  function submitInput(input: PartInput, value: string) {
    const field = input.field || "text";
    return pane.runPartAction(input.action, { ...(input.args ?? {}), [field]: value });
  }
</script>

<!-- The parts sit inside a <pre> for tool output, so the markup has no whitespace between tags. -->
{#snippet content(part: Part)}{@const view = bundleView(part.bundle ?? {}, interactive, part.file)}{#if view && "frame" in view}<ArtifactFrame html={view.frame} kind={view.kind} caption={view.caption} {heading} />{:else if view && "markdown" in view}<div class="part-md"><Markdown text={view.markdown} /></div>{:else if view && "html" in view}<span class="block">{@html view.html}</span>{:else if view && "block" in view}<span class="block"><Block block={view.block} /></span>{:else if view && "input" in view}<PartInputBar input={view.input} onSubmit={submitInput} />{:else if view && "image" in view}<img src={view.image} alt={view.alt} />{:else if view}<span class="block">{view.text}</span>{/if}{/snippet}
<Parts {nodes} {folds} {tabs} {content} hideTitle={heading} onAction={runAction} />

<style>
  .part-md {
    white-space: normal;
    font-family: var(--sans);
    font-size: var(--small);
    line-height: 1.55;
  }
  img {
    max-width: 100%;
    max-height: var(--image-height);
    display: block;
    border-radius: 6px;
  }
</style>
