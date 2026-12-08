<script lang="ts">
  import type { Edge, EdgeKind, Module, ModuleMap } from "./map.ts";
  import { blob, tree } from "./repo.ts";

  let { map }: { map: ModuleMap } = $props();

  const width = 760;
  const nodeWidth = 124;
  const nodeHeight = 46;
  const columnGap = 44;
  const rowHeight = 76;
  const padding = 24;
  const height = $derived(padding * 2 + (map.rows - 1) * rowHeight + nodeHeight);

  const position = $derived.by(() => {
    const rowCounts = new Map<number, number>();
    for (const m of map.modules) rowCounts.set(m.row, (rowCounts.get(m.row) ?? 0) + 1);
    return new Map(
      map.modules.map((m) => {
        const count = rowCounts.get(m.row) ?? 1;
        const x = width / 2 + (m.column - (count - 1) / 2) * (nodeWidth + columnGap);
        const y = padding + (map.rows - 1 - m.row) * rowHeight;
        return [m.name, { x, y }];
      }),
    );
  });

  const byName = $derived(new Map(map.modules.map((m) => [m.name, m])));
  const largest = $derived(Math.max(1, ...map.modules.map((m) => m.lines)));

  let hovered = $state<string | null>(null);
  let selected = $state<string | null>(null);
  const active = $derived(hovered ?? selected);
  const module = $derived(selected ? byName.get(selected) : undefined);

  const touches = (edge: Edge, name: string | null) => name !== null && (edge.from === name || edge.to === name);
  const neighbours = $derived(
    new Set(map.edges.filter((e) => e.kind !== "unused" && touches(e, active)).flatMap((e) => [e.from, e.to])),
  );

  const percent = (part: number, whole: number) => `${whole === 0 ? 0 : Math.round((100 * part) / whole)}%`;
  const lineCount = (lines: number) => (lines >= 1000 ? `${(lines / 1000).toFixed(1)}k` : `${lines}`);

  const ports = $derived.by(() => {
    const slots = new Map<string, number>();
    const spread = (edges: Edge[], end: "from" | "to", other: "from" | "to") => {
      const groups = Map.groupBy(edges, (e) => e[end]);
      for (const group of groups.values()) {
        group.sort((a, b) => position.get(a[other])!.x - position.get(b[other])!.x);
        group.forEach((e, i) => slots.set(`${e.from}>${e.to}:${end}`, (i + 1) / (group.length + 1) - 0.5));
      }
    };
    spread(map.edges, "from", "to");
    spread(map.edges, "to", "from");
    return slots;
  });

  function path(edge: Edge) {
    const from = position.get(edge.from)!;
    const to = position.get(edge.to)!;
    const down = to.y > from.y;
    const usable = nodeWidth - 24;
    const x1 = from.x + ports.get(`${edge.from}>${edge.to}:from`)! * usable;
    const x2 = to.x + ports.get(`${edge.from}>${edge.to}:to`)! * usable;
    const y1 = down ? from.y + nodeHeight : from.y;
    const y2 = down ? to.y - 3 : to.y + nodeHeight + 3;
    const span = Math.round(Math.abs(to.y - from.y) / rowHeight);
    const side = Math.sign(x2 - x1 || x1 - width / 2 || 1);
    const bow = span > 1 ? side * Math.min(40, (span - 1) * 14) : 0;
    const bend = (y2 - y1) * 0.45;
    return `M ${x1} ${y1} C ${x1 + bow} ${y1 + bend}, ${x2 + bow} ${y2 - bend}, ${x2} ${y2}`;
  }

  const strokeWidth = (edge: Edge) =>
    edge.kind === "unused" ? 1 : Math.min(4, 0.75 + Math.log2(edge.imports + 1) * 0.45);

  function edgeOpacity(edge: Edge) {
    if (active === null) return edge.kind === "exception" ? 0.55 : edge.kind === "used" ? 0.06 : 0;
    return touches(edge, active) ? 0.95 : 0.03;
  }

  const sorted = (edges: Edge[]) => edges.toSorted((a, b) => b.imports - a.imports || a.to.localeCompare(b.to));
  const outgoing = $derived(module ? sorted(map.edges.filter((e) => e.from === module.name && e.kind !== "unused")) : []);
  const incoming = $derived(module ? sorted(map.edges.filter((e) => e.to === module.name && e.kind !== "unused")) : []);
  const unused = $derived(module ? map.edges.filter((e) => e.from === module.name && e.kind === "unused") : []);
  const ranked = $derived(map.modules.toSorted((a, b) => b.lines - a.lines));

  function toggle(name: string) {
    selected = selected === name ? null : name;
  }

  const kinds: { kind: EdgeKind; label: string }[] = [
    { kind: "used", label: "imports, width by count" },
    { kind: "exception", label: "allowed for named files only" },
    { kind: "unused", label: "allowed, not used" },
  ];
</script>

<div class="map">
  <figure>
    <svg viewBox="0 0 {width} {height}" role="group" aria-label="Module layers and the imports between them">
      <defs>
        {#each kinds as { kind } (kind)}
          <marker id="arrow-{kind}" viewBox="0 0 8 8" refX="7" refY="4" markerWidth="6" markerHeight="6" orient="auto">
            <path d="M 0 0 L 8 4 L 0 8 z" class="head {kind}" />
          </marker>
        {/each}
      </defs>

      {#each map.edges as edge (`${edge.from}>${edge.to}`)}
        <path
          d={path(edge)}
          class="edge {edge.kind}"
          class:out={edge.kind !== "exception" && active !== null && edge.from === active}
          class:in={edge.kind !== "exception" && active !== null && edge.to === active}
          stroke-width={strokeWidth(edge)}
          opacity={edgeOpacity(edge)}
          marker-end="url(#arrow-{edge.kind})"
        >
          <title>{edge.from} → {edge.to}: {edge.kind === "unused" ? "allowed, not used" : `${edge.imports} imports`}</title>
        </path>
      {/each}

      {#each map.modules as m (m.name)}
        {@const p = position.get(m.name)!}
        <g
          class="node"
          class:selected={selected === m.name}
          class:dim={active !== null && active !== m.name && !neighbours.has(m.name)}
          transform="translate({p.x - nodeWidth / 2} {p.y})"
          role="button"
          tabindex="0"
          aria-pressed={selected === m.name}
          aria-label="{m.name}, {m.lines} lines, {m.tests} in tests"
          onmouseenter={() => (hovered = m.name)}
          onmouseleave={() => (hovered = null)}
          onfocus={() => (hovered = m.name)}
          onblur={() => (hovered = null)}
          onclick={() => toggle(m.name)}
          onkeydown={(e) => (e.key === "Enter" || e.key === " ") && (e.preventDefault(), toggle(m.name))}
        >
          <rect width={nodeWidth} height={nodeHeight} rx="8" />
          <rect class="size" x="8" y={nodeHeight - 9} width={((nodeWidth - 16) * m.lines) / largest} height="3" rx="1.5" />
          <rect class="size source" x="8" y={nodeHeight - 9} width={((nodeWidth - 16) * (m.lines - m.tests)) / largest} height="3" rx="1.5" />
          <text x={nodeWidth / 2} y="20" class="name">{m.name}</text>
          <text x={nodeWidth / 2} y="33" class="lines"
            >{lineCount(m.lines - m.tests)} + <tspan class="tests">{lineCount(m.tests)}</tspan> lines</text
          >
        </g>
      {/each}
    </svg>

    <figcaption>
      {#each kinds as { kind, label } (kind)}
        <span><svg width="26" height="8"><line x1="0" y1="4" x2="26" y2="4" class="edge {kind}" stroke-width="2" /></svg>{label}</span>
      {/each}
      <span><span class="key source"></span>source lines</span>
      <span><span class="key tests"></span>test lines</span>
      <span>Lower rows are the modules others build on.</span>
    </figcaption>
  </figure>

  <aside>
    {#if module}
      <h2><a href={tree(module.name)}>{module.name}/</a></h2>
      <p class="stats">
        {module.lines.toLocaleString()} lines in {module.files.length} files:
        {(module.lines - module.tests).toLocaleString()} source and {module.tests.toLocaleString()} in tests
        ({percent(module.tests, module.lines)})
      </p>

      {#if outgoing.length}
        <h3><span class="key out"></span>Imports</h3>
        <ul class="links">
          {#each outgoing as e (e.to)}
            <li>
              <button onclick={() => (selected = e.to)}>{e.to}</button>
              <span class:warn={e.kind === "exception"}>{e.imports}{e.kind === "exception" ? " · named files only" : ""}</span>
            </li>
          {/each}
        </ul>
      {/if}

      {#if incoming.length}
        <h3><span class="key in"></span>Imported by</h3>
        <ul class="links">
          {#each incoming as e (e.from)}
            <li>
              <button onclick={() => (selected = e.from)}>{e.from}</button>
              <span class:warn={e.kind === "exception"}>{e.imports}{e.kind === "exception" ? " · named files only" : ""}</span>
            </li>
          {/each}
        </ul>
      {/if}

      {#if unused.length}
        <h3>Allowed, not used</h3>
        <p class="unused">{unused.map((e) => e.to).join(", ")}</p>
      {/if}

      <h3>Files</h3>
      {@const maxFileLines = Math.max(1, module.files[0]?.lines ?? 1)}
      <ul class="files">
        {#each module.files as file (file.path)}
          <li>
            <a href={blob(file.path)}>{file.path.slice(module.name.length + 1)}</a>
            <span
              class="bar"
              style:--source={(file.lines - file.tests) / maxFileLines}
              style:--share={file.lines / maxFileLines}
            ></span>
            <span class="count">{file.lines.toLocaleString()}</span>
          </li>
        {/each}
      </ul>
    {:else}
      <h2>By size</h2>
      <ul class="files">
        {#each ranked as m (m.name)}
          <li>
            <button onclick={() => (selected = m.name)}>{m.name}</button>
            <span class="bar" style:--source={(m.lines - m.tests) / largest} style:--share={m.lines / largest}></span>
            <span class="count">{m.lines.toLocaleString()}</span>
          </li>
        {/each}
      </ul>
    {/if}
  </aside>
</div>

<style>
  .map {
    --tests: color-mix(in srgb, var(--accent) 50%, var(--bg));
    display: grid;
    grid-template-columns: minmax(0, 1fr) 20rem;
    gap: 1.5rem;
    align-items: start;
  }

  @media (max-width: 900px) {
    .map {
      grid-template-columns: 1fr;
    }
  }

  figure {
    margin: 0;
  }

  svg {
    display: block;
    width: 100%;
    height: auto;
  }

  .edge {
    fill: none;
    transition: opacity 120ms;
  }

  .edge.used {
    stroke: var(--muted);
  }

  .edge.exception {
    stroke: var(--warn);
  }

  .edge.out {
    stroke: var(--accent);
  }

  .edge.in {
    stroke: var(--in);
  }

  .edge.unused {
    stroke: var(--muted);
    stroke-dasharray: 3 4;
  }

  .head {
    fill: context-stroke;
  }

  .key {
    display: inline-block;
    width: 12px;
    height: 3px;
    border-radius: 2px;
    margin-right: 6px;
    vertical-align: middle;
  }

  .key.out {
    background: var(--accent);
  }

  .key.in {
    background: var(--in);
  }

  .key.source {
    background: var(--accent);
  }

  .key.tests {
    background: var(--tests);
  }

  .node {
    cursor: pointer;
    outline: none;
    transition: opacity 120ms;
  }

  .node rect:first-child {
    fill: var(--node);
    stroke: var(--line);
    stroke-width: 1;
  }

  .node:hover rect:first-child,
  .node:focus-visible rect:first-child {
    stroke: var(--accent);
  }

  .node.selected rect:first-child {
    stroke: var(--accent);
    stroke-width: 2;
  }

  .node.dim {
    opacity: 0.3;
  }

  .size {
    fill: var(--tests);
  }

  .size.source {
    fill: var(--accent);
    opacity: 0.8;
  }

  .lines .tests {
    fill: color-mix(in srgb, var(--accent) 70%, var(--bg));
  }

  text {
    text-anchor: middle;
    fill: var(--fg);
  }

  .name {
    font-weight: 600;
    font-size: 14px;
  }

  .lines {
    font-size: 10.5px;
    fill: var(--muted);
  }

  figcaption {
    display: flex;
    flex-wrap: wrap;
    gap: 0.4rem 1.25rem;
    color: var(--muted);
    font-size: 0.8rem;
    margin-top: 0.5rem;
  }

  figcaption span {
    display: inline-flex;
    align-items: center;
    gap: 0.4rem;
  }

  figcaption svg {
    width: 26px;
  }

  aside {
    background: var(--panel);
    border: 1px solid var(--line);
    border-radius: 10px;
    padding: 1rem 1.1rem;
    position: sticky;
    top: 1rem;
    max-height: calc(100vh - 2rem);
    overflow: auto;
  }

  h2 {
    font-size: 1.15rem;
    margin: 0 0 0.2rem;
  }

  h3 {
    font-size: 0.75rem;
    text-transform: uppercase;
    letter-spacing: 0.06em;
    color: var(--muted);
    margin: 1.1rem 0 0.35rem;
  }

  .stats,
  .unused {
    color: var(--muted);
    margin: 0;
    font-size: 0.9rem;
  }

  ul {
    list-style: none;
    margin: 0;
    padding: 0;
  }

  .links li {
    display: flex;
    justify-content: space-between;
    padding: 0.1rem 0;
  }

  .links span {
    color: var(--muted);
    font-variant-numeric: tabular-nums;
  }

  .warn {
    color: var(--warn) !important;
  }

  .files li {
    display: grid;
    grid-template-columns: minmax(0, 1fr) 4rem 3.5rem;
    align-items: center;
    gap: 0.5rem;
    padding: 0.1rem 0;
    font-size: 0.88rem;
  }

  .files a,
  .files button {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    text-align: left;
  }

  .bar {
    height: 4px;
    border-radius: 2px;
    background: linear-gradient(
      to right,
      var(--accent) calc(var(--source) * 100%),
      var(--tests) 0 calc(var(--share) * 100%),
      var(--line) 0
    );
  }

  .count {
    text-align: right;
    color: var(--muted);
    font-variant-numeric: tabular-nums;
  }

  button {
    font: inherit;
    color: var(--accent);
    background: none;
    border: 0;
    padding: 0;
    cursor: pointer;
  }

  button:hover {
    text-decoration: underline;
  }
</style>
