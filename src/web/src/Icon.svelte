<script lang="ts">
  import { resolveIcon } from "./icons.ts";
  import { app } from "./state.svelte.ts";

  let { name, class: className = "" }: { name?: string | null; class?: string } = $props();

  const icon = $derived(resolveIcon(name, app.options.icons));
</script>

{#if icon}
  <svg
    class="icon {className}"
    viewBox={icon.viewBox}
    aria-hidden="true"
    focusable="false"
  >
    {#each icon.shapes as shape, i (i)}
      {#if shape.tag === "path"}
        <path
          d={shape.d}
          fill={shape.fill}
          fill-rule={shape.fillRule}
          stroke={shape.stroke}
          stroke-width={shape.strokeWidth}
          stroke-linecap={shape.lineCap}
          stroke-linejoin={shape.lineJoin}
        />
      {:else if shape.tag === "rect"}
        <rect
          x={shape.x}
          y={shape.y}
          width={shape.width}
          height={shape.height}
          rx={shape.rx}
          ry={shape.ry}
          fill={shape.fill}
          fill-rule={shape.fillRule}
          stroke={shape.stroke}
          stroke-width={shape.strokeWidth}
          stroke-linecap={shape.lineCap}
          stroke-linejoin={shape.lineJoin}
        />
      {:else if shape.tag === "circle"}
        <circle
          cx={shape.cx}
          cy={shape.cy}
          r={shape.r}
          fill={shape.fill}
          stroke={shape.stroke}
          stroke-width={shape.strokeWidth}
        />
      {:else if shape.tag === "ellipse"}
        <ellipse
          cx={shape.cx}
          cy={shape.cy}
          rx={shape.rx}
          ry={shape.ry}
          fill={shape.fill}
          stroke={shape.stroke}
          stroke-width={shape.strokeWidth}
        />
      {:else if shape.tag === "line"}
        <line
          x1={shape.x1}
          y1={shape.y1}
          x2={shape.x2}
          y2={shape.y2}
          stroke={shape.stroke}
          stroke-width={shape.strokeWidth}
          stroke-linecap={shape.lineCap}
        />
      {:else if shape.tag === "polyline"}
        <polyline
          points={shape.points}
          fill={shape.fill}
          stroke={shape.stroke}
          stroke-width={shape.strokeWidth}
          stroke-linecap={shape.lineCap}
          stroke-linejoin={shape.lineJoin}
        />
      {:else if shape.tag === "polygon"}
        <polygon
          points={shape.points}
          fill={shape.fill}
          fill-rule={shape.fillRule}
          stroke={shape.stroke}
          stroke-width={shape.strokeWidth}
          stroke-linecap={shape.lineCap}
          stroke-linejoin={shape.lineJoin}
        />
      {/if}
    {/each}
  </svg>
{/if}

<style>
  :where(.icon) {
    width: 1em;
    height: 1em;
    flex-shrink: 0;
    display: inline-block;
    vertical-align: -0.15em;
  }
</style>
