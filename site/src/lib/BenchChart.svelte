<script lang="ts" generics="T extends { name: string }">
  import type { Point, Series } from "#lib/bench.ts";
  import { day } from "#lib/bench.ts";
  import { commitAt } from "#lib/links.ts";

  type NumericKey<U> = { [K in keyof U]: U[K] extends number | undefined ? K : never }[keyof U];

  let {
    series,
    metric,
    format,
    threshold = 0.01,
    period,
    selected = false,
    marked,
    onzoom,
    onselect,
  }: {
    series: Series<T>;
    metric: NumericKey<Point<T>>;
    format: (n: number) => string;
    /** The smallest change from the previous commit that gets a dot. */
    threshold?: number;
    /** The span of the points, such as "7 days", shown after the total change. */
    period: string;
    /** Whether the chart is outlined as the chosen chart. */
    selected?: boolean;
    /** The commit to mark when the pointer is not on the chart. */
    marked?: string;
    /** Receives the first and last points of a range selected by dragging across the chart. */
    onzoom?: (from: Point<T>, to: Point<T>) => void;
    /** Called when the chart is clicked without dragging, or when Enter is pressed on it. */
    onselect?: () => void;
  } = $props();

  const width = 320;
  const height = 110;
  const pad = { top: 8, right: 8, bottom: 8, left: 8 };

  const values = $derived(series.points.map((p) => Number(p[metric])));
  const range = $derived.by(() => {
    const low = Math.min(...values);
    const high = Math.max(...values);
    const span = Math.max(high - low, high * 0.1, 1);
    const middle = (high + low) / 2;
    return { low: middle - span * 0.6, high: middle + span * 0.6 };
  });

  const x = (index: number) =>
    values.length === 1 ? width / 2 : pad.left + (index / (values.length - 1)) * (width - pad.left - pad.right);
  const y = (value: number) =>
    pad.top + (1 - (value - range.low) / (range.high - range.low)) * (height - pad.top - pad.bottom);

  const path = $derived(values.map((v, i) => `${i === 0 ? "M" : "L"}${x(i).toFixed(1)},${y(v).toFixed(1)}`).join(""));

  const change = (index: number) => {
    if (index === 0) return 0;
    const before = values[index - 1];
    return before === 0 ? (values[index] === 0 ? 0 : 1) : (values[index] - before) / before;
  };

  const ticks = $derived(
    [0, 1, 2, 3]
      .map((n) => Math.round((n * (values.length - 1)) / 3))
      .filter((i, n, all) => n === 0 || day(series.points[i].time) !== day(series.points[all[n - 1]].time)),
  );

  const jumps = $derived(values.map((_, i) => i).filter((i) => Math.abs(change(i)) >= threshold));

  let active: number | null = $state(null);
  const markedIndex = $derived(marked === undefined ? -1 : series.points.findIndex((p) => p.commit === marked));
  const pointed = $derived(active !== null && active < values.length ? active : markedIndex >= 0 ? markedIndex : null);
  const shown = $derived(pointed ?? values.length - 1);
  const point: Point<T> = $derived(series.points[shown]);

  const first = $derived(values[0]);
  const last = $derived(values[values.length - 1]);
  const total = $derived(first === 0 ? 0 : (last - first) / first);

  const percent = (ratio: number) => `${ratio > 0 ? "+" : ratio < 0 ? "−" : ""}${Math.abs(ratio * 100).toFixed(1)}%`;

  let drag: { start: number; end: number } | null = $state(null);

  function nearest(event: PointerEvent): number {
    const svg = event.currentTarget as SVGSVGElement;
    const box = svg.getBoundingClientRect();
    const at = ((event.clientX - box.left) / box.width) * width;
    let best = 0;
    for (let i = 1; i < values.length; i++) if (Math.abs(x(i) - at) < Math.abs(x(best) - at)) best = i;
    return best;
  }

  function pick(event: PointerEvent) {
    active = nearest(event);
    if (drag) drag.end = active;
  }

  function startDrag(event: PointerEvent) {
    if (event.button !== 0) return;
    const index = nearest(event);
    drag = { start: index, end: index };
    (event.currentTarget as SVGSVGElement).setPointerCapture(event.pointerId);
  }

  function endDrag() {
    if (!drag) return;
    const from = Math.min(drag.start, drag.end);
    const to = Math.max(drag.start, drag.end);
    drag = null;
    if (to <= from || !onzoom) {
      onselect?.();
      return;
    }
    active = null;
    onzoom(series.points[from], series.points[to]);
  }

  function step(event: KeyboardEvent) {
    if (event.key === "Enter") {
      event.preventDefault();
      onselect?.();
      return;
    }
    const delta = event.key === "ArrowLeft" ? -1 : event.key === "ArrowRight" ? 1 : 0;
    if (delta === 0) return;
    event.preventDefault();
    active = Math.min(values.length - 1, Math.max(0, shown + delta));
  }
</script>

<figure class="chart" class:selected>
  <figcaption>
    <span class="name">{series.name}</span>
    <span class="value">{format(last)}</span>
    {#if values.length > 1}
      <span class="total" class:worse={total > 0} class:better={total < 0}>{percent(total)} over {period}</span>
    {/if}
  </figcaption>
  <svg
    viewBox="0 0 {width} {height}"
    role="slider"
    aria-label={series.name}
    aria-valuemin={0}
    aria-valuemax={values.length - 1}
    aria-valuenow={shown}
    aria-valuetext="{format(values[shown])} at {point.commit.slice(0, 8)}, {point.subject}"
    tabindex="0"
    onpointerdown={startDrag}
    onpointermove={pick}
    onpointerup={endDrag}
    onpointercancel={() => (drag = null)}
    onpointerleave={() => (active = null)}
    onkeydown={step}
    onblur={() => (active = null)}
  >
    {#if drag && drag.end !== drag.start}
      {@const left = x(Math.min(drag.start, drag.end))}
      <rect class="selection" x={left} y={pad.top} width={x(Math.max(drag.start, drag.end)) - left} height={height - pad.top - pad.bottom} />
    {/if}
    <line class="grid" x1={pad.left} x2={width - pad.right} y1={y(first)} y2={y(first)} />
    <path d={path} />
    {#each jumps as i (i)}
      <circle class="jump" class:worse={change(i) > 0} class:better={change(i) < 0} cx={x(i)} cy={y(values[i])} r="4" />
    {/each}
    {#if values.length === 1}
      <circle class="only" cx={x(0)} cy={y(values[0])} r="4" />
    {/if}
    {#if pointed !== null}
      <line class="cross" x1={x(shown)} x2={x(shown)} y1={pad.top} y2={height - pad.bottom} />
      <circle class="focus" cx={x(shown)} cy={y(values[shown])} r="4.5" />
    {/if}
  </svg>
  <div class="ticks">
    {#each ticks as i (i)}
      <span style="left: {(x(i) / width) * 100}%">{day(series.points[i].time)}</span>
    {/each}
  </div>
  <p class="readout">
    <strong>{format(values[shown])}</strong>
    {#if shown > 0}
      <span class:worse={change(shown) > 0} class:better={change(shown) < 0}>{percent(change(shown))}</span>
    {/if}
    <a href={commitAt(point.commit)}><code>{point.commit.slice(0, 8)}</code></a>
    <span class="subject">{point.subject}</span>
  </p>
</figure>

<style>
  .chart.selected {
    border-color: var(--accent);
    box-shadow: 0 0 0 1px var(--accent);
  }

  .chart {
    margin: 0;
    padding: 0.75rem 0.9rem 0.6rem;
    border: 1px solid var(--line);
    border-radius: 8px;
    background: var(--panel);
    min-width: 0;
  }

  figcaption {
    display: flex;
    flex-wrap: wrap;
    align-items: baseline;
    gap: 0.25rem 0.6rem;
  }

  .name {
    font-weight: 600;
  }

  .value {
    font-variant-numeric: tabular-nums;
  }

  .total {
    color: var(--muted);
    font-size: 0.85rem;
  }

  svg {
    display: block;
    width: 100%;
    height: auto;
    margin: 0.4rem 0;
    overflow: visible;
    cursor: crosshair;
    touch-action: pan-y;
  }

  svg:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }

  path {
    fill: none;
    stroke: var(--accent);
    stroke-width: 2;
    stroke-linejoin: round;
    stroke-linecap: round;
    vector-effect: non-scaling-stroke;
  }

  .grid {
    stroke: var(--line);
    stroke-width: 1;
    vector-effect: non-scaling-stroke;
  }

  .selection {
    fill: var(--accent);
    opacity: 0.15;
  }

  .cross {
    stroke: var(--muted);
    stroke-width: 1;
    vector-effect: non-scaling-stroke;
  }

  circle {
    stroke: var(--panel);
    stroke-width: 2;
    vector-effect: non-scaling-stroke;
  }

  .only,
  .focus {
    fill: var(--accent);
  }

  circle.worse {
    fill: var(--warn);
  }

  circle.better {
    fill: var(--in);
  }

  .ticks {
    position: relative;
    height: 1.1rem;
    margin: -0.2rem 0 0.3rem;
    font-size: 0.75rem;
    color: var(--muted);
  }

  .ticks span {
    position: absolute;
    transform: translateX(-50%);
    white-space: nowrap;
  }

  .ticks span:first-child {
    transform: none;
  }

  .ticks span:last-child:not(:first-child) {
    transform: translateX(-100%);
  }

  .readout {
    display: flex;
    gap: 0.5rem;
    align-items: baseline;
    margin: 0;
    font-size: 0.85rem;
    min-width: 0;
  }

  .readout strong,
  .readout span:not(.subject) {
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }

  .subject {
    color: var(--muted);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  span.worse::before {
    content: "▲ ";
    color: var(--warn);
  }

  span.better::before {
    content: "▼ ";
    color: var(--in);
  }
</style>
