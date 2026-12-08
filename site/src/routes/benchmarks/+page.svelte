<script lang="ts">
  import BenchChart from "#lib/BenchChart.svelte";
  import { series } from "#lib/bench.ts";

  let { data } = $props();

  const scaled = (units: string[], base: number) => (n: number) => {
    let index = 0;
    while (Math.abs(n) >= base && index < units.length - 1) {
      n /= base;
      index++;
    }
    return `${index === 0 ? n : n.toFixed(n < 10 ? 2 : n < 100 ? 1 : 0)} ${units[index]}`.trim();
  };

  const metrics = [
    { key: "instructions", label: "Instructions", format: scaled(["", "k", "M", "G"], 1000) },
    { key: "allocations", label: "Allocations", format: scaled(["", "k", "M"], 1000) },
    { key: "bytes", label: "Bytes allocated", format: scaled(["B", "kB", "MB", "GB"], 1000) },
    { key: "peak", label: "Peak memory", format: scaled(["B", "kB", "MB", "GB"], 1000) },
  ] as const;

  let metric: (typeof metrics)[number] = $state(metrics[0]);
  const all = $derived(series(data.history));
</script>

<svelte:head>
  <title>Benchmarks · jig</title>
</svelte:head>

<article class="bench">
  <div class="prose">
    <h1>Benchmarks</h1>
    <p>
      Each commit on master runs the benchmarks in <code>bench/</code>. Each benchmark runs its work once under
      Cachegrind. Cachegrind counts the executed instructions. The harness counts the allocations and the allocated
      bytes. Unlike time, these counts do not change with the load on the machine. A change in a count comes from a
      change in the code.
    </p>
    <p>
      A dot marks each change of 1% or more from the previous commit: orange for an increase, green for a decrease.
      Lower is better. Point at a chart, or focus it and use the arrow keys, to read the value at each commit.
    </p>
  </div>

  {#if all.length === 0}
    <p>No results yet.</p>
  {:else}
    <div class="metrics" role="group" aria-label="Metric">
      {#each metrics as m (m.key)}
        <button aria-pressed={metric.key === m.key} onclick={() => (metric = m)}>{m.label}</button>
      {/each}
    </div>

    <div class="grid">
      {#each all as s (s.name)}
        <BenchChart series={s} metric={metric.key} format={metric.format} />
      {/each}
    </div>

    <details class="prose">
      <summary>Latest results as a table</summary>
      <table>
        <thead>
          <tr><th>Benchmark</th>{#each metrics as m (m.key)}<th>{m.label}</th>{/each}</tr>
        </thead>
        <tbody>
          {#each all as s (s.name)}
            {@const latest = s.points[s.points.length - 1]}
            <tr><td>{s.name}</td>{#each metrics as m (m.key)}<td>{m.format(latest[m.key])}</td>{/each}</tr>
          {/each}
        </tbody>
      </table>
    </details>
  {/if}
</article>

<style>
  :global(body:has(main > .bench)) {
    --page-width: 80rem;
  }

  .bench > .prose {
    max-width: 46rem;
  }

  .metrics {
    display: flex;
    flex-wrap: wrap;
    gap: 0.4rem;
    margin: 1.25rem 0 1rem;
  }

  .metrics button {
    font: inherit;
    padding: 0.3rem 0.75rem;
    border: 1px solid var(--line);
    border-radius: 999px;
    background: var(--panel);
    color: var(--fg);
    cursor: pointer;
  }

  .metrics button[aria-pressed="true"] {
    border-color: var(--accent);
    color: var(--accent);
    font-weight: 600;
  }

  .grid {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(min(100%, 22rem), 1fr));
    gap: 1rem;
  }

  details {
    margin-top: 1.5rem;
  }

  td:not(:first-child),
  th:not(:first-child) {
    text-align: right;
    font-variant-numeric: tabular-nums;
  }
</style>
