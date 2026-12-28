<script lang="ts">
  import type { Snippet } from "svelte";
  import type { Part } from "$protocol";
  import { usePane } from "./context.ts";
  import type { Renders } from "./conversions.svelte.ts";
  import { app } from "./state.svelte.ts";

  let { partKey, part, renders, content }: {
    partKey: string;
    /** A part with `deferred`. */
    part: Part;
    renders: Renders;
    /** Draws the bundle of a part. */
    content: Snippet<[Part]>;
  } = $props();

  const pane = usePane();
  let root: HTMLElement;
  let visible = $state(false);
  const id = $derived(part.deferred!.id);
  const mime = $derived(part.deferred!.mime);
  /** The ID of the content whose image has loaded or will not load. */
  let settled = $state("");
  /** The size that the image takes under the limits on its width and height. */
  const reserved = $derived.by(() => {
    const size = part.deferred!.image_size;
    if (!size || settled === id) return undefined;
    const ratio = size.width / size.height;
    return `width: min(${size.width}px, 100%, var(--image-height) * ${ratio}); aspect-ratio: ${ratio}; overflow: hidden`;
  });

  $effect(() => {
    const observer = new IntersectionObserver((entries) => {
      visible = entries.at(-1)!.isIntersecting;
    });
    observer.observe(root);
    return () => observer.disconnect();
  });

  $effect(() => {
    const { conversions } = pane.connection;
    void conversions.generation;
    const { colors } = app;
    const [key, wanted] = [partKey, id];
    if (!visible || !colors) return;
    return conversions.read({ id, mime }, colors, (result) => {
      renders.settle(key, wanted, result);
      if (!result?.mime.startsWith("image/")) settled = wanted;
    });
  });
</script>

<!-- The part can sit inside a <pre>, so the markup has no whitespace between tags. -->
<div class="deferred" bind:this={root} style={reserved} onloadcapture={() => (settled = id)} onerrorcapture={() => (settled = id)}>{@render content(renders.shown(partKey, part))}</div>
