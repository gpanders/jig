<script lang="ts">
  import { onMount } from "svelte";

  let { level, draft }: { level: () => number; draft: string } = $props();

  let canvas: HTMLCanvasElement;
  const step = 5;
  const bar = 3;

  onMount(() => {
    const context = canvas.getContext("2d")!;
    const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
    let levels: number[] = [];

    const draw = () => {
      const { clientWidth: width, clientHeight: height } = canvas;
      const count = Math.floor((width + step - bar) / step);
      levels = [...levels, level()].slice(-count);
      canvas.width = width * devicePixelRatio;
      canvas.height = height * devicePixelRatio;
      context.scale(devicePixelRatio, devicePixelRatio);
      context.fillStyle = getComputedStyle(canvas).color;
      context.beginPath();
      for (let i = 0; i < count; i++) {
        const size = Math.max(bar, (levels[i - count + levels.length] ?? 0) * height);
        context.roundRect(i * step, (height - size) / 2, bar, size, bar / 2);
      }
      context.fill();
    };

    draw();
    const timer = setInterval(draw, reduced ? 500 : 50);
    return () => clearInterval(timer);
  });
</script>

{#if draft}<div class="draft">{draft}</div>{/if}
<div class="row">
  <span role="status">Listening…</span>
  <canvas bind:this={canvas} aria-hidden="true"></canvas>
</div>

<style>
  .draft { margin-bottom: 4px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-size: var(--smaller); color: var(--faint); }
  .row { display: flex; align-items: center; gap: 14px; height: 24px; color: var(--muted); }
  canvas { flex: 1; min-width: 0; width: 0; height: 24px; color: var(--error); }
</style>
