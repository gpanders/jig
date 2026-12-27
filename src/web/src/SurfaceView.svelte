<script lang="ts">
  import { tick, untrack } from "svelte";
  import Block from "./Block.svelte";
  import { usePane } from "./context.ts";
  import { Renders } from "./conversions.svelte.ts";
  import type { Part, PartAction, SurfaceView as SurfaceViewport } from "$protocol";
  import PartInputBar from "./PartInputBar.svelte";
  import Parts from "./Parts.svelte";
  import { type PartNode, partTree } from "./parts.svelte.ts";
  import { type PartInput, bundleView, isFrameFillSurface } from "./render.ts";
  import ArtifactFrame from "./transcript/ArtifactFrame.svelte";
  import Markdown from "./transcript/Markdown.svelte";

  const pane = usePane();
  let container = $state<HTMLDivElement | null>(null);
  const surface = $derived(pane.surface != null ? pane.connection.surfaces.get(pane.surface) ?? null : null);
  const nodes = $derived(surface ? partTree(surface.parts) : []);
  const tabs = $derived(surface ? pane.connection.tabsOf(surface.id) : undefined);
  const surfaceId = $derived(surface?.id);
  const renders = $derived.by(() => {
    void surfaceId;
    return new Renders();
  });
  $effect(() => {
    const [current, parts] = [renders, surface?.parts ?? []];
    untrack(() => current.retain(parts));
  });
  const hasData = $derived(surface != null && surface.data !== undefined && surface.data !== null);
  const frameFill = $derived.by(() => {
    if (!surface || nodes.length === 0) return false;
    const shown = (node: PartNode): PartNode => ({
      ...node,
      part: renders.shown(node.key, node.part),
      children: node.children.map(shown),
    });
    return isFrameFillSurface(
      nodes.map(shown),
      tabs ? (node) => tabs.active(node.key, node.children as typeof nodes) : undefined,
    );
  });
  const surfaceVersion = $derived(surface?.version ?? 0);

  let measureCanvas: HTMLCanvasElement | null = null;

  function measureCharWidth(style: CSSStyleDeclaration): number {
    const fontSize = parseFloat(style.fontSize) || 13;
    if (typeof document !== "undefined") {
      measureCanvas ??= document.createElement("canvas");
      const ctx = measureCanvas.getContext("2d");
      if (ctx) {
        ctx.font = style.font || `${style.fontSize} ${style.fontFamily}`;
        const w = ctx.measureText("00000000").width / 8;
        if (w > 0) return w;
      }
    }
    return fontSize * 0.6;
  }

  function measureViewport(el: HTMLElement): SurfaceViewport | null {
    const style = getComputedStyle(el);
    const padX = (parseFloat(style.paddingLeft) || 0) + (parseFloat(style.paddingRight) || 0);
    const padY = (parseFloat(style.paddingTop) || 0) + (parseFloat(style.paddingBottom) || 0);
    const innerW = Math.floor(el.clientWidth - padX);
    const innerH = Math.floor(el.clientHeight - padY);
    if (innerW <= 0 || innerH <= 0) return null;

    const view: SurfaceViewport = { width: innerW, height: innerH };
    const pre = el.querySelector<HTMLElement>(".surface-code");
    if (pre) {
      const ps = getComputedStyle(pre);
      const prePadX =
        (parseFloat(ps.paddingLeft) || 0) +
        (parseFloat(ps.paddingRight) || 0) +
        (parseFloat(ps.borderLeftWidth) || 0) +
        (parseFloat(ps.borderRightWidth) || 0);
      const prePadY =
        (parseFloat(ps.paddingTop) || 0) +
        (parseFloat(ps.paddingBottom) || 0) +
        (parseFloat(ps.borderTopWidth) || 0) +
        (parseFloat(ps.borderBottomWidth) || 0);
      const charW = measureCharWidth(ps);
      const lineH = parseFloat(ps.lineHeight) || (parseFloat(ps.fontSize) || 13) * 1.55;
      const cols = Math.floor((innerW - prePadX) / charW);
      const rows = Math.floor((innerH - prePadY) / lineH);
      if (cols > 0 && rows > 0) {
        view.cols = cols;
        view.rows = rows;
      }
    }
    return view;
  }

  $effect(() => {
    const el = container;
    const surfaceId = pane.surface;
    const paneId = pane.id;
    const connection = pane.connection;
    if (!el || !surfaceId) return;

    let timer: ReturnType<typeof setTimeout> | undefined;
    const report = () => {
      connection.setSurfaceView(paneId, surfaceId, measureViewport(el));
    };
    report();

    if (typeof ResizeObserver === "undefined") {
      return () => connection.setSurfaceView(paneId, surfaceId, null);
    }
    const observer = new ResizeObserver(() => {
      clearTimeout(timer);
      timer = setTimeout(report, 80);
    });
    observer.observe(el);
    return () => {
      clearTimeout(timer);
      observer.disconnect();
      connection.setSurfaceView(paneId, surfaceId, null);
    };
  });

  $effect(() => {
    const el = container;
    const surfaceId = pane.surface;
    const paneId = pane.id;
    const connection = pane.connection;
    void surfaceVersion;
    if (!el || !surfaceId) return;
    connection.setSurfaceView(paneId, surfaceId, measureViewport(el));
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
  function runPartAction(action: PartAction) {
    const agent = surface?.agent || pane.connection.root;
    return pane.runPartAction(action.name, action.args, agent);
  }

  const tabScroll = new Map<string, number>();
  let lastSurfaceId: string | null = null;
  $effect(() => {
    const id = surface?.id ?? null;
    if (id !== lastSurfaceId) {
      tabScroll.clear();
      lastSurfaceId = id;
    }
  });

  function handleTabSelect(_containerKey: string, prevKey: string | null, nextKey: string) {
    const el = container;
    if (!el) return;
    if (prevKey != null) tabScroll.set(prevKey, el.scrollTop);
    const targetScroll = tabScroll.get(nextKey) ?? 0;
    void tick().then(() => {
      if (container) container.scrollTop = targetScroll;
    });
  }

  function submitPartInput(input: PartInput, value: string) {
    const agent = surface?.agent || pane.connection.root;
    const field = input.field || "text";
    return pane.runPartAction(input.action, { ...(input.args ?? {}), [field]: value }, agent);
  }
</script>

<div class="surface-view" class:frame-fill={frameFill} bind:this={container}>
  {#if !surface}
    <div class="empty">Waiting for surface "{pane.surface}"…</div>
  {:else if nodes.length === 0}
    <div class="empty">Surface "{surface.title || surface.id}" is empty.</div>
  {:else}
    {#key surface.id}
      {#snippet content(part: Part)}
        {@const view = bundleView(part.bundle ?? {}, true, part.file)}
        {#if view && "markdown" in view}
          <div class="surface-md"><Markdown text={view.markdown} /></div>
        {:else if view && "frame" in view}
          <ArtifactFrame
            html={view.frame}
            kind={view.kind}
            caption={view.caption}
            heading={surface.title || surface.id}
            fill={frameFill}
            data={surface.data}
            hasData={hasData}
            dataVersion={surface.version}
            allowedActions={surface.actions}
            onAction={invokeAction}
          />
        {:else if view && "html" in view}
          <pre class="surface-code">{@html view.html}</pre>
        {:else if view && "block" in view}
          <pre class="surface-code"><Block block={view.block} /></pre>
        {:else if view && "input" in view}
          <PartInputBar input={view.input} onSubmit={submitPartInput} />
        {:else if view && "image" in view}
          <img class="surface-image" src={view.image} alt={view.alt} />
        {:else if view}
          <pre class="surface-code">{view.text}</pre>
        {/if}
      {/snippet}
      <Parts {nodes} folds={pane.connection.foldsOf(surface.id)} {tabs} {renders} {content} hideTitle={surface.title} onAction={runPartAction} onTabSelect={handleTabSelect} />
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
    --part-gap: 10px;
  }
  .surface-view { --part-gap: 16px; }
  .frame-fill > :global(.part) {
    flex: 1;
    min-height: 0;
    display: flex;
    flex-direction: column;
  }
  .frame-fill > :global(.part:has(> .part-input-bar)) {
    flex: 0 0 auto;
  }
  .frame-fill :global(.deferred) {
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
