<script lang="ts">
  import Block from "./Block.svelte";
  import { usePane } from "./context.ts";
  import type { Part } from "$protocol";
  import Parts from "./Parts.svelte";
  import { partTree } from "./parts.svelte.ts";
  import { surfacePartView } from "./render.ts";
  import ArtifactFrame from "./transcript/ArtifactFrame.svelte";
  import Markdown from "./transcript/Markdown.svelte";

  const pane = usePane();
  const surface = $derived(pane.surface != null ? pane.connection.surfaces.get(pane.surface) ?? null : null);
  const nodes = $derived(surface ? partTree(surface.parts) : []);
  const hasData = $derived(surface != null && surface.data !== undefined && surface.data !== null);
  const singleFrame = $derived.by(() => {
    if (surface?.parts.length !== 1 || nodes[0].foldable) return false;
    const { view } = surfacePartView(surface.parts[0]);
    return view != null && "frame" in view;
  });

  function invokeAction(name: string, args: unknown): Promise<unknown> {
    if (!surface) return Promise.reject(new Error("surface is not available"));
    const agent = surface.agent || pane.connection.root;
    return new Promise((resolve, reject) => {
      pane.connection.request(
        "action_run",
        { agent, name, surface: surface.id, ...(args !== undefined && { args }) },
        (result, error) => {
          if (error) {
            reject(new Error(error.message || error.code || "action failed"));
            return true;
          }
          resolve(result);
          return true;
        },
      );
    });
  }
</script>

<div class="surface-view" class:frame-fill={singleFrame}>
  {#if !surface}
    <div class="empty">Waiting for surface "{pane.surface}"…</div>
  {:else if nodes.length === 0}
    <div class="empty">Surface "{surface.title || surface.id}" is empty.</div>
  {:else}
    {#key surface.id}
      {#snippet content(part: Part)}
        {@const shown = surfacePartView(part)}
        {#if shown.markdown != null}
          <div class="surface-md"><Markdown text={shown.markdown} /></div>
        {:else if shown.view && "frame" in shown.view}
          <ArtifactFrame
            html={shown.view.frame}
            kind={shown.view.kind}
            caption={shown.view.caption}
            heading={surface.title || surface.id}
            fill={singleFrame}
            data={surface.data}
            hasData={hasData}
            dataVersion={surface.version}
            allowedActions={surface.actions}
            onAction={invokeAction}
          />
        {:else if shown.view && "html" in shown.view}
          <pre class="surface-code">{@html shown.view.html}</pre>
        {:else if shown.view && "block" in shown.view}
          <pre class="surface-code"><Block block={shown.view.block} /></pre>
        {:else if shown.view && "image" in shown.view}
          <img class="surface-image" src={shown.view.image} alt={shown.view.alt} />
        {:else if shown.view}
          <pre class="surface-code">{shown.view.text}</pre>
        {/if}
      {/snippet}
      <Parts {nodes} folds={pane.connection.foldsOf(surface.id)} {content} hideTitle={surface.title} />
    {/key}
  {/if}
</div>

<style>
  .surface-view {
    flex: 1;
    min-height: 0;
    overflow: auto;
    padding: 16px 20px 24px;
    display: flex;
    flex-direction: column;
  }
  .surface-view.frame-fill {
    overflow: hidden;
    padding: 10px 14px 14px;
  }
  .surface-view { --part-gap: 16px; }
  .frame-fill > :global(.part) {
    flex: 1;
    min-height: 0;
    display: flex;
    flex-direction: column;
  }
  .surface-md {
    max-width: 78ch;
    line-height: 1.6;
  }
  .surface-code {
    background: var(--code-bg);
    border: 1px solid var(--line);
    border-radius: 8px;
    padding: 12px 14px;
    font: var(--code-size)/1.55 var(--mono);
    white-space: pre;
    overflow-x: auto;
  }
  .surface-image {
    max-width: 100%;
    height: auto;
    border-radius: 8px;
    align-self: flex-start;
  }
  .empty {
    color: var(--muted);
    font-size: var(--small);
    padding: 12px 0;
  }
</style>
