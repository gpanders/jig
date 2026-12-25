<script lang="ts">
  import { fitPath, shortPath } from "../path.ts";
  import { app } from "../state.svelte.ts";

  let { cwd }: { cwd: string } = $props();

  let el = $state<HTMLElement>();
  let width = $state(0);
  let measure: CanvasRenderingContext2D | null = null;

  const shown = $derived.by(() => {
    void app.options.font.interface;
    if (!el || width <= 0) return shortPath(cwd);
    const style = getComputedStyle(el);
    const font = style.font || `${style.fontStyle} ${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
    return fitPath(cwd, width + 1, (candidate) => textWidth(candidate, font));
  });

  function textWidth(text: string, font: string): number {
    measure ??= document.createElement("canvas").getContext("2d");
    if (!measure) return 0;
    measure.font = font;
    return measure.measureText(text).width;
  }

  $effect(() => {
    if (!el) return;
    width = el.getBoundingClientRect().width;
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver((entries) => (width = entries[0]?.contentRect.width ?? 0));
    observer.observe(el);
    return () => observer.disconnect();
  });
</script>

<span class="cwd" bind:this={el} title={cwd}>
  <span class="full" aria-hidden="true">{shortPath(cwd)}</span>
  <span class="shown">{shown}</span>
</span>

<style>
  .cwd { display: grid; flex: 0 1 auto; min-width: 0; overflow: hidden; white-space: nowrap; }
  .full, .shown { grid-area: 1 / 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; }
  .full { visibility: hidden; }
</style>
