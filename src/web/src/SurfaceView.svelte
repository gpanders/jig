<script lang="ts">
  import Block from "./Block.svelte";
  import { usePane } from "./context.ts";
  import { bundleView } from "./render.ts";
  import ArtifactFrame from "./transcript/ArtifactFrame.svelte";
  import Markdown from "./transcript/Markdown.svelte";

  const pane = usePane();
  const surface = $derived(pane.surface != null ? pane.connection.surfaces.get(pane.surface) ?? null : null);
  const parts = $derived.by(() => {
    if (!surface) return [];
    return surface.parts
      .map((part) => {
        const bundle = part.bundle ?? {};
        const markdown = !part.file && typeof bundle["text/markdown"] === "string" ? bundle["text/markdown"] : null;
        return {
          title: part.title ?? "",
          markdown,
          view: markdown == null ? bundleView(bundle, true, part.file) : null,
        };
      })
      .filter((part) => part.markdown != null || part.view != null || part.title);
  });
  const hasData = $derived(surface != null && surface.data !== undefined && surface.data !== null);
  const singleFrame = $derived(parts.length === 1 && parts[0].view != null && "frame" in parts[0].view);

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
  {:else if parts.length === 0}
    <div class="empty">Surface "{surface.title || surface.id}" is empty.</div>
  {:else}
    {#key surface.id}
      {#each parts as part, index (index)}
        <section class="part" class:fill={singleFrame}>
          {#if part.title && part.title !== surface.title}
            <div class="part-title">{part.title}</div>
          {/if}
          {#if part.markdown != null}
            <div class="surface-md"><Markdown text={part.markdown} /></div>
          {:else if part.view && "frame" in part.view}
            <ArtifactFrame
              html={part.view.frame}
              kind={part.view.kind}
              caption={part.view.caption}
              heading={surface.title || surface.id}
              fill={singleFrame}
              data={surface.data}
              hasData={hasData}
              dataVersion={surface.version}
              allowedActions={surface.actions}
              onAction={invokeAction}
            />
          {:else if part.view && "html" in part.view}
            <pre class="surface-code">{@html part.view.html}</pre>
          {:else if part.view && "block" in part.view}
            <pre class="surface-code"><Block block={part.view.block} /></pre>
          {:else if part.view && "image" in part.view}
            <img class="surface-image" src={part.view.image} alt={part.view.alt} />
          {:else if part.view}
            <pre class="surface-code">{part.view.text}</pre>
          {/if}
        </section>
      {/each}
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
    gap: 16px;
  }
  .surface-view.frame-fill {
    overflow: hidden;
    padding: 10px 14px 14px;
  }
  .part {
    display: flex;
    flex-direction: column;
    gap: 8px;
    min-width: 0;
  }
  .part.fill {
    flex: 1;
    min-height: 0;
  }
  .part-title {
    color: var(--muted);
    font-size: var(--smaller);
    font-weight: 500;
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
