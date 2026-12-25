<script lang="ts">
  let { levels }: { levels: number[] } = $props();

  const step = 5;
  const height = 24;
  const width = $derived(levels.length * step - 2);
  const path = $derived(
    levels.map((level, i) => {
      const size = level * (height - 3);
      return `M${i * step + 1.5} ${(height - size) / 2}v${size}`;
    }).join(""),
  );
</script>

<span class="scan">
  <svg viewBox="0 0 {width} {height}" {width} {height} aria-hidden="true"><path d={path} /></svg>
  <svg class="light" viewBox="0 0 {width} {height}" {width} {height} aria-hidden="true"><path d={path} /></svg>
</span>
<span class="label" role="status">Transcribing…</span>

<style>
  .scan { display: grid; min-width: 0; color: var(--faint); }
  svg { grid-area: 1 / 1; max-width: 100%; fill: none; stroke: currentColor; stroke-width: 3; stroke-linecap: round; }
  .light {
    color: var(--accent);
    mask: linear-gradient(90deg, transparent 35%, #000 50%, transparent 65%) 0 0 / 300% 100% no-repeat;
    animation: scan 1.5s linear infinite;
  }
  @keyframes scan { from { mask-position: 100% 0; } to { mask-position: 0 0; } }
  .label { position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%); }
  @media (prefers-reduced-motion: reduce) {
    .light { display: none; }
    .label { position: static; width: auto; height: auto; clip-path: none; }
  }
</style>
