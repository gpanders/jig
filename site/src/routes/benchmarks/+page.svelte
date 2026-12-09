<script lang="ts">
  import BenchChart from "#lib/BenchChart.svelte";
  import { groups, series } from "#lib/bench.ts";

  let { data } = $props();

  const scaled = (units: string[], base: number) => (n: number) => {
    let index = 0;
    while (Math.abs(n) >= base && index < units.length - 1) {
      n /= base;
      index++;
    }
    return `${index === 0 ? n : n.toFixed(n < 10 ? 2 : n < 100 ? 1 : 0)} ${units[index]}`.trim();
  };
  const count = scaled(["", "k", "M", "G"], 1000);
  const bytes = scaled(["B", "kB", "MB", "GB"], 1000);
  const time = (ns: number) => (ns < 1e9 ? `${(ns / 1e6).toFixed(ns < 1e7 ? 2 : 1)} ms` : `${(ns / 1e9).toFixed(2)} s`);

  const metrics = [
    { key: "instructions", label: "Instructions", format: count },
    { key: "allocations", label: "Allocations", format: count },
    { key: "bytes", label: "Bytes allocated", format: bytes },
    { key: "peak", label: "Peak memory", format: bytes },
  ] as const;

  const programMetrics = [
    { key: "wall_ns", label: "Wall time", format: time, threshold: 0.05 },
    { key: "cpu_ns", label: "CPU time", format: time, threshold: 0.02 },
    { key: "rss", label: "Peak memory", format: bytes, threshold: 0.01 },
    { key: "instructions", label: "Instructions", format: count, threshold: 0.01 },
  ] as const;

  let metric: (typeof metrics)[number] = $state(metrics[0]);
  let programMetric: (typeof programMetrics)[number] = $state(programMetrics[0]);
  const parts = $derived(groups(data.history));
  const programs = $derived(
    series(data.history, (r) => r.programs?.filter((p) => p[programMetric.key] !== undefined)),
  );
  const sizes = $derived(
    series(data.history, (r) =>
      [
        { name: "Executable size", size: r.size },
        { name: "Without debug info", size: r.size_without_debug },
      ].filter((s): s is { name: string; size: number } => s.size !== undefined),
    ),
  );
  const latest = $derived(data.history.at(-1));
</script>

<svelte:head>
  <title>Benchmarks · jig</title>
</svelte:head>

<article class="bench">
  <div class="prose">
    <h1>Benchmarks</h1>
    <p>
      Each commit on master runs the benchmarks in <code>bench/</code> on a CI machine. The program benchmarks run the
      <code>jig</code> executable. The other benchmarks run one part of jig at a time. Lower is better for every result.
    </p>
    <p>
      A dot marks each notable change from the previous commit (5% for wall time, 2% for CPU time, 1% for other
      metrics): orange for an increase, green for a decrease. Point at a chart, or focus it and use the arrow keys, to
      read the value at each commit.
    </p>
  </div>

  {#if data.history.length === 0}
    <p>No results yet.</p>
  {:else}
    {#if latest?.programs && latest.programs.length > 0}
      <section>
        <div class="prose">
          <h2>The jig program</h2>
          <p>
            Each benchmark starts a core with <code>jig serve</code> on a fake model and attaches one UI to it. The fake
            model replies at once, so the results show jig's own cost. The executable is a <code>ReleaseSafe</code> build
            with the fake model.
          </p>
          <p>
            Wall time varies with the load on the CI machine. CPU time leaves out waits for a free CPU, so it varies less.
            It sums CPU time across all threads. Instructions and memory vary the least. Instructions count only jig's own
            code. Kernel work for jig, such as file writes, is not counted. On Linux, the executable holds its debug info.
            On macOS, the debug info stays in separate files. To compare the two, use the size without debug info.
          </p>
        </div>

        <dl class="headline">
          {#if latest.size !== undefined}
            <div>
              <dt>Executable size</dt>
              <dd><strong>{bytes(latest.size)}</strong></dd>
              {#if latest.size_without_debug !== undefined}
                <dd class="description">{bytes(latest.size_without_debug)} without debug info</dd>
              {/if}
            </div>
          {/if}
          {#each latest.programs as p (p.name)}
            <div>
              <dt>{p.name}</dt>
              <dd>
                <strong>{time(p.wall_ns)}</strong>
                {#if p.cpu_ns !== undefined}· {time(p.cpu_ns)} CPU{/if} · {bytes(p.rss)}
              </dd>
              <dd class="description">{p.description}</dd>
            </div>
          {/each}
        </dl>

        <div class="metrics" role="group" aria-label="Program metric">
          {#each programMetrics as m (m.key)}
            <button aria-pressed={programMetric.key === m.key} onclick={() => (programMetric = m)}>{m.label}</button>
          {/each}
        </div>
        {#if programs.length === 0}
          <p class="prose">No results for this metric yet.</p>
        {/if}
        <div class="grid">
          {#each programs as s (s.name)}
            <BenchChart
              series={s}
              metric={programMetric.key}
              format={programMetric.format}
              threshold={programMetric.threshold}
            />
          {/each}
          {#each sizes as s (s.name)}
            <BenchChart series={s} metric="size" format={bytes} />
          {/each}
        </div>
      </section>
    {/if}

    <section>
      <div class="prose">
        <h2>Parts of jig</h2>
        <p>
          Each benchmark runs its work once under Cachegrind. Cachegrind counts the executed instructions. The harness
          counts the allocations and the allocated bytes. Unlike time, these counts do not change with the load on the
          machine. A change in a count comes from a change in the code.
        </p>
      </div>

      <div class="metrics" role="group" aria-label="Metric">
        {#each metrics as m (m.key)}
          <button aria-pressed={metric.key === m.key} onclick={() => (metric = m)}>{m.label}</button>
        {/each}
      </div>

      {#each parts as group (group.name)}
        <div class="family">
          {#if group.name}
            <h3><code>{group.name}</code></h3>
            <p>{group.description}</p>
          {:else}
            <h3>Other benchmarks</h3>
          {/if}
        </div>
        <div class="grid">
          {#each group.series as s (s.name)}
            <BenchChart series={s} metric={metric.key} format={metric.format} />
          {/each}
        </div>
      {/each}

      <details class="prose">
        <summary>Latest results as a table</summary>
        <table>
          <thead>
            <tr><th>Benchmark</th>{#each metrics as m (m.key)}<th>{m.label}</th>{/each}</tr>
          </thead>
          <tbody>
            {#each parts as group (group.name)}
              {#each group.series as s (s.name)}
                {@const last = s.points[s.points.length - 1]}
                <tr><td>{s.name}</td>{#each metrics as m (m.key)}<td>{m.format(last[m.key])}</td>{/each}</tr>
              {/each}
            {/each}
          </tbody>
        </table>
      </details>
    </section>
  {/if}
</article>

<style>
  :global(body:has(main > .bench)) {
    --page-width: 80rem;
  }

  .bench .prose,
  .family {
    max-width: 46rem;
  }

  section + section {
    margin-top: 2.5rem;
  }

  .family {
    margin-top: 1.75rem;
  }

  .family h3 {
    margin: 0;
  }

  .family p {
    margin: 0.25rem 0 0.75rem;
    color: var(--muted);
  }

  .headline {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(min(100%, 16rem), 1fr));
    gap: 1rem;
    margin: 1.25rem 0 0;
  }

  .headline > div {
    padding: 0.75rem 0.9rem;
    border: 1px solid var(--line);
    border-radius: 8px;
    background: var(--panel);
  }

  .headline dt {
    font-size: 0.85rem;
    color: var(--muted);
  }

  .headline dd {
    margin: 0.2rem 0 0;
    font-variant-numeric: tabular-nums;
  }

  .headline strong {
    font-size: 1.4rem;
  }

  .headline .description {
    font-size: 0.85rem;
    color: var(--muted);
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
