<script lang="ts">
  import BenchChart from "#lib/BenchChart.svelte";
  import { day, groups, marked, series, within, type Change, type Range } from "#lib/bench.ts";
  import { commitAt } from "#lib/links.ts";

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
    { key: "instructions", label: "Instructions", format: count, about: "Instructions executed, counted by Cachegrind." },
    { key: "allocations", label: "Allocations", format: count, about: "The number of heap allocations." },
    { key: "bytes", label: "Bytes allocated", format: bytes, about: "The total size of all heap allocations." },
    { key: "peak", label: "Peak memory", format: bytes, about: "The most heap memory in use at one time." },
  ] as const;

  const programMetrics = [
    { key: "instructions", label: "Instructions", format: count, threshold: 0.01, about: "Instructions executed in jig's code, without kernel work.", noisy: false },
    { key: "rss", label: "Peak memory", format: bytes, threshold: 0.01, about: "The largest resident set size of the process.", noisy: false },
    { key: "cpu_ns", label: "CPU time", format: time, threshold: 0.02, about: "Time on a CPU, summed over all threads.", noisy: true },
    { key: "wall_ns", label: "Wall time", format: time, threshold: 0.05, about: "Elapsed time. It varies with the load on the CI machine.", noisy: true },
  ] as const;

  const ranges: { label: string; range: Range }[] = [
    { label: "7 days", range: { days: 7 } },
    { label: "30 days", range: { days: 30 } },
    { label: "90 days", range: { days: 90 } },
    { label: "All", range: { all: true } },
  ];

  const percent = (ratio: number) => `${ratio > 0 ? "+" : "−"}${Math.abs(ratio * 100).toFixed(1)}%`;

  let selected = $state(0);
  let zoom: { from: string; to: string } | null = $state(null);
  const history = $derived(within(data.history, zoom ?? ranges[selected].range));
  const period = $derived.by(() => {
    if (zoom) return `${day(zoom.from)} to ${day(zoom.to)}`;
    return "days" in ranges[selected].range ? ranges[selected].label : "all commits";
  });
  const onzoom = (from: { time: string }, to: { time: string }) => (zoom = { from: from.time, to: to.time });

  let metric: (typeof metrics)[number] = $state(metrics[0]);
  let programMetric: (typeof programMetrics)[number] = $state(programMetrics[0]);
  const parts = $derived(groups(history));
  const programs = $derived(
    series(history, (r) => r.programs?.filter((p) => p[programMetric.key] !== undefined)),
  );
  const sizes = $derived(
    series(history, (r) =>
      [{ name: "Executable size", size: r.size_without_debug }].filter(
        (s): s is { name: string; size: number } => s.size !== undefined,
      ),
    ),
  );
  const latest = $derived(data.history.at(-1));

  const changeCount = 10;
  const byName = (name: string | null) => (s: { name: string }) => name === null || s.name === name;
  const newest = (changes: Change<unknown>[]) =>
    changes.sort((a, b) => Date.parse(b.point.time) - Date.parse(a.point.time)).slice(0, changeCount);

  let chosenProgram: string | null = $state(null);
  let chosenPart: string | null = $state(null);
  let hovered: { name: string; commit: string } | null = $state(null);
  const programChanges = $derived(
    newest([
      ...marked(programs.filter(byName(chosenProgram)), programMetric.key, programMetric.threshold),
      ...marked(sizes.filter(byName(chosenProgram)), "size", 0.01),
    ] as Change<unknown>[]),
  );
  const partChanges = $derived(
    newest(marked(parts.flatMap((g) => g.series).filter(byName(chosenPart)), metric.key, 0.01) as Change<unknown>[]),
  );
  const markOf = (name: string) => (hovered?.name === name ? hovered.commit : undefined);
</script>

<svelte:head>
  <title>Benchmarks · jig</title>
</svelte:head>

<article class="bench">
  <div class="prose">
    <h1>Benchmarks</h1>
    <p>
      Each commit on master runs the benchmarks in <code>bench/</code> on a CI machine. Lower is better. A dot marks a
      notable change from the previous commit: orange for an increase, green for a decrease. Point at a chart to read
      the value at each commit. Drag across a chart to zoom all charts to those commits.
    </p>
  </div>

  {#snippet rangeRow()}
    <div class="row">
      <span class="label" id="range-label">Range</span>
      <div class="segments" role="group" aria-labelledby="range-label">
        {#each ranges as r, index (r.label)}
          <button aria-pressed={!zoom && selected === index} onclick={() => ((selected = index), (zoom = null))}>
            {r.label}
          </button>
        {/each}
      </div>
      {#if zoom}
        <span class="zoomed">Zoomed to {history.length} commits, {period}</span>
        <button class="reset" onclick={() => (zoom = null)}>Reset zoom</button>
      {/if}
    </div>
  {/snippet}

  {#snippet changesTable(changes: Change<unknown>[], chosen: string | null, clear: () => void)}
    <div class="changes-head">
      {#if chosen}
        <h3>Marked changes in {chosen}</h3>
        <span class="hint">Newest first.</span>
        <button class="link" onclick={clear}>Show all</button>
      {:else}
        <h3>Marked changes</h3>
        <span class="hint">Newest first. Click a chart to list only its changes.</span>
      {/if}
    </div>
    {#if changes.length === 0}
      <p class="hint">No marked changes in this range.</p>
    {:else}
      <table class="changes">
        <thead>
          <tr>
            {#if !chosen}<th class="name">Benchmark</th>{/if}<th class="date">Date</th><th class="change">Change</th><th
              class="commit">Commit</th
            ><th>Subject</th>
          </tr>
        </thead>
        <tbody>
          {#each changes as c (c.name + c.point.commit)}
            <tr
              onpointerenter={() => (hovered = { name: c.name, commit: c.point.commit })}
              onpointerleave={() => (hovered = null)}
            >
              {#if !chosen}<td>{c.name}</td>{/if}
              <td>{day(c.point.time)}</td>
              <td class:worse={c.change > 0} class:better={c.change < 0}>{percent(c.change)}</td>
              <td>
                <a
                  href={commitAt(c.point.commit)}
                  onfocus={() => (hovered = { name: c.name, commit: c.point.commit })}
                  onblur={() => (hovered = null)}><code>{c.point.commit.slice(0, 8)}</code></a
                >
              </td>
              <td class="subject">{c.point.subject}</td>
            </tr>
          {/each}
        </tbody>
      </table>
    {/if}
  {/snippet}

  {#if data.history.length === 0}
    <p>No results yet.</p>
  {:else}
    {#if latest?.programs && latest.programs.length > 0}
      <section>
        <div class="prose">
          <h2>The jig program</h2>
          <p>
            Each benchmark runs a release build of <code>jig</code> with safety
            checks enabled on a fake model. The fake model replies at once, so
            the results show jig's own cost.
          </p>
        </div>

        <dl class="headline">
          {#if latest.size_without_debug !== undefined}
            <div>
              <dt>Executable size</dt>
              <dd><strong>{bytes(latest.size_without_debug)}</strong></dd>
              <dd class="description">Without debug info.</dd>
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

        <div class="controls">
          <div class="row">
            <span class="label" id="program-metric-label">Metric</span>
            <div class="buttons" role="group" aria-labelledby="program-metric-label">
              {#each programMetrics as m (m.key)}
                <button aria-pressed={programMetric.key === m.key} title={m.about} onclick={() => (programMetric = m)}>
                  {m.label}
                </button>
              {/each}
            </div>
          </div>
          {@render rangeRow()}
        </div>
        {#if programMetric.noisy}
          <p class="disclaimer">
            {programMetric.label} is unreliable across commits because it depends on the CI runner and machine load. Use
            Instructions or Peak memory to track real changes.
          </p>
        {/if}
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
              {period}
              {onzoom}
              selected={chosenProgram === s.name}
              marked={markOf(s.name)}
              onselect={() => (chosenProgram = chosenProgram === s.name ? null : s.name)}
            />
          {/each}
          {#each sizes as s (s.name)}
            <BenchChart
              series={s}
              metric="size"
              format={bytes}
              {period}
              {onzoom}
              selected={chosenProgram === s.name}
              marked={markOf(s.name)}
              onselect={() => (chosenProgram = chosenProgram === s.name ? null : s.name)}
            />
          {/each}
        </div>
        {@render changesTable(programChanges, chosenProgram, () => (chosenProgram = null))}
      </section>
    {/if}

    <section>
      <div class="prose">
        <h2>Parts of jig</h2>
        <p>
          Each benchmark runs one part of jig once under Cachegrind. The counts do not change with the load on the
          machine.
        </p>
      </div>

      <div class="controls">
        <div class="row">
          <span class="label" id="metric-label">Metric</span>
          <div class="buttons" role="group" aria-labelledby="metric-label">
            {#each metrics as m (m.key)}
              <button aria-pressed={metric.key === m.key} title={m.about} onclick={() => (metric = m)}>{m.label}</button>
            {/each}
          </div>
        </div>
        {@render rangeRow()}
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
            <BenchChart
              series={s}
              metric={metric.key}
              format={metric.format}
              {period}
              {onzoom}
              selected={chosenPart === s.name}
              marked={markOf(s.name)}
              onselect={() => (chosenPart = chosenPart === s.name ? null : s.name)}
            />
          {/each}
        </div>
      {/each}

      {@render changesTable(partChanges, chosenPart, () => (chosenPart = null))}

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

  .controls {
    display: flex;
    flex-direction: column;
    gap: 0.5rem;
    margin: 1.25rem 0 1rem;
  }

  .row {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 0.4rem 0.6rem;
  }

  .label {
    width: 3.5rem;
    font-size: 0.85rem;
    color: var(--muted);
  }

  .buttons {
    display: flex;
    flex-wrap: wrap;
    gap: 0.4rem;
  }

  .segments {
    display: inline-flex;
    border: 1px solid var(--line);
    border-radius: 6px;
    overflow: hidden;
  }

  .segments button {
    padding: 0.3rem 0.85rem;
    border: 0;
    border-right: 1px solid var(--line);
    border-radius: 0;
    background: none;
  }

  .segments button:last-child {
    border-right: 0;
  }

  .segments button[aria-pressed="true"] {
    background: color-mix(in srgb, var(--accent) 15%, transparent);
    color: var(--accent);
    font-weight: 600;
  }

  .reset {
    padding: 0.3rem 0.75rem;
    border-radius: 999px;
  }

  .buttons button {
    padding: 0.3rem 0.75rem;
    border-radius: 999px;
  }

  .buttons button[aria-pressed="true"] {
    border-color: var(--accent);
    color: var(--accent);
    font-weight: 600;
  }

  .zoomed {
    margin-left: 0.4rem;
    color: var(--muted);
    font-size: 0.9rem;
  }

  .disclaimer {
    margin: -0.4rem 0 1rem;
    max-width: 46rem;
    font-size: 0.9rem;
    color: var(--muted);
  }

  .grid {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(min(100%, 22rem), 1fr));
    gap: 1rem;
  }

  .changes-head {
    display: flex;
    flex-wrap: wrap;
    align-items: baseline;
    gap: 0.25rem 0.75rem;
    margin-top: 1.5rem;
  }

  .changes-head h3 {
    margin: 0;
    font-size: 1rem;
  }

  .hint {
    color: var(--muted);
    font-size: 0.85rem;
  }

  .link {
    padding: 0;
    border: 0;
    background: none;
    color: var(--accent);
    font-size: 0.85rem;
    cursor: pointer;
  }

  .changes tbody tr:hover td {
    background: color-mix(in srgb, var(--accent) 10%, transparent);
  }

  .changes {
    width: 100%;
    margin-top: 0.5rem;
    table-layout: fixed;
  }

  .changes th {
    text-align: left;
  }

  .changes th.name {
    width: 24%;
  }

  .changes th.date {
    width: 5rem;
  }

  .changes th.change,
  .changes th.commit {
    width: 7rem;
  }

  .changes td {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .changes td.worse::before {
    content: "▲ ";
    color: var(--warn);
  }

  .changes td.better::before {
    content: "▼ ";
    color: var(--in);
  }

  .changes .subject {
    color: var(--muted);
  }

  details {
    margin-top: 1.5rem;
  }

  details td:not(:first-child),
  details th:not(:first-child) {
    text-align: right;
    font-variant-numeric: tabular-nums;
  }
</style>
