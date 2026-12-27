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
    return conversions.read({ id, mime }, colors, (result) => renders.settle(key, wanted, result));
  });
</script>

<!-- The part can sit inside a <pre>, so the markup has no whitespace between tags. -->
<div class="deferred" bind:this={root}>{@render content(renders.shown(partKey, part))}</div>
