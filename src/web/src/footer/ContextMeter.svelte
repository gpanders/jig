<script lang="ts">
  import type { ContextStyle } from "../options.ts";
  import { contextMeter } from "../usage.ts";

  let { usage, as }: {
    usage: { context_tokens: number; context_window: number } | null | undefined;
    as: ContextStyle;
  } = $props();

  const context = $derived(contextMeter(usage));
  const thousands = (tokens: number) => `${Math.round(tokens / 1000)}k`;
</script>

{#if context && usage}
  <span
    class="context {context.level} {as}"
    role="meter"
    aria-label="Context usage"
    aria-valuemin={0}
    aria-valuemax={100}
    aria-valuenow={context.percent}
    title={context.title}
  >
    {#if as === "ring"}
      <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="3" aria-hidden="true">
        <circle class="track" cx="10" cy="10" r="7.5" />
        <circle cx="10" cy="10" r="7.5" pathLength="100" stroke-dasharray={`${context.fill} 100`} transform="rotate(-90 10 10)" />
      </svg>
    {:else if as === "bar"}
      <span class="fill" style:width={`${context.fill}%`}></span>
    {:else if as === "percent"}
      {context.percent}%
    {:else}
      {thousands(usage.context_tokens)} / {thousands(usage.context_window)}
    {/if}
  </span>
{/if}

<style>
  .context { display: inline-flex; align-items: center; flex-shrink: 0; color: var(--accent); font-variant-numeric: tabular-nums; }
  .context.warning { color: var(--warning); }
  .context.error { color: var(--error); }
  .bar {
    width: 32px; height: 6px; overflow: hidden; border-radius: 999px; background: var(--line);
    transform: translateY(0.5px);
  }
  .fill { display: block; height: 100%; background: currentColor; transition: width 150ms ease; }
  .ring svg { width: 14px; height: 14px; }
  .track { stroke: var(--line); }
  @media (max-width: 760px) { .ring svg { width: 18px; height: 18px; } }
</style>
