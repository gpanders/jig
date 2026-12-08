<script lang="ts">
  import { onDestroy, untrack } from "svelte";
  import {
    group,
    Machine,
    node,
    normal,
    record,
    type Agent,
    type Edge,
    type Graph,
    type Layout,
    type Play,
    type Step,
  } from "./machine.ts";
  import * as notes from "./notes.ts";
  import Icon from "./Icon.svelte";

  let { graph, layout, module }: { graph: Graph; layout: Layout; module: WebAssembly.Module } = $props();

  const nodeWidth = 176;
  const nodeHeight = 44;
  const columnGap = 14;
  const rowHeight = 64;
  const side = 110;
  const padding = 20;
  const width = $derived(side * 2 + layout.width * nodeWidth + (layout.width - 1) * columnGap);
  const height = $derived(padding * 2 + (layout.rows - 1) * rowHeight + nodeHeight);

  const center = (n: string) => {
    const place = layout.places[n];
    return { x: width / 2 + place.column * (nodeWidth + columnGap), y: padding + place.row * rowHeight };
  };

  const machine = new Machine(untrack(() => module));

  type Entry = { label: string; from: string; to: string; commands: string[]; bytes: Uint8Array };

  let agent = $state<Agent>(machine.agent());
  let log = $state<Entry[]>([]);
  let previous = $state<Agent | null>(null);
  let hovered = $state<number | null>(null);
  let pointed = $state<string | null>(null);
  let version = $state(0);
  let start = $state(0);
  let playing = $state(false);
  let timer: ReturnType<typeof setInterval> | undefined;

  const current = $derived(node(agent));
  const options = $derived.by(() => {
    void version;
    return machine.options();
  });
  const grouped = $derived(Map.groupBy(options, (o) => group(machine.events[o.index])));
  const hoveredTarget = $derived.by(() => {
    const option = options.find((o) => o.index === hovered);
    return option ? node(option.step.agent) : null;
  });
  const reached = $derived(new Set(log.map((e) => e.to)));
  const described = $derived(pointed ?? current);
  const last = $derived(log.at(-1));
  const play = $derived.by(() => {
    const p: Play = { prompted: false, replies: 0 };
    for (const entry of log.slice(start)) record(p, entry.label);
    return p;
  });
  const next = $derived.by(() => {
    void version;
    return normal(machine, play);
  });
  const faults = $derived(options.filter((o) => machine.events[o.index] in notes.faults));

  function refresh() {
    agent = machine.agent();
    version++;
  }

  function apply(index: number) {
    const bytes = machine.save();
    const from = node(machine.agent());
    const step = machine.step(index) as Step;
    previous = JSON.parse(JSON.stringify(agent));
    log.push({ label: machine.events[index], from, to: node(step.agent), commands: step.commands, bytes });
    hovered = null;
    refresh();
  }

  function undo() {
    pause();
    const last = log.pop();
    if (!last) return;
    machine.load(last.bytes);
    start = Math.min(start, log.length);
    previous = null;
    refresh();
  }

  function pause() {
    clearInterval(timer);
    playing = false;
  }

  function advance() {
    if (next === null) return pause();
    apply(next);
  }

  function toggle() {
    if (playing) return pause();
    if (next === null && current === "idle") start = log.length;
    playing = true;
    advance();
    timer = setInterval(advance, 1500);
  }

  onDestroy(pause);

  function reset() {
    pause();
    machine.reset();
    start = 0;
    log = [];
    previous = null;
    refresh();
  }

  function visit(target: string) {
    reset();
    for (const index of graph.paths[target]) apply(index);
  }

  function toggleJobs() {
    machine.setJobs(!agent.has_jobs);
    refresh();
  }

  const payload = (label: string) => label.slice(group(label).length).trim();
  const short = (n: string) => n.replace(/^running\./, "").replace(".", " · ");
  const lines = (n: string) => n.replace(/^running\./, "").split(".");

  const box = (name: string) => {
    const g = layout.groups.find((x) => x.name === name)!;
    const members = graph.nodes.filter((n) => n.startsWith(`${name}.`)).map(center);
    const left = Math.min(...members.map((p) => p.x)) - nodeWidth / 2 - 10;
    const right = Math.max(...members.map((p) => p.x)) + nodeWidth / 2 + 10;
    const top = padding + g.top * rowHeight - 22;
    return { left, right, top, bottom: padding + g.bottom * rowHeight + nodeHeight + 10 };
  };

  const shared = $derived(
    layout.groups.flatMap((g) => {
      const members = graph.nodes.filter((n) => n.startsWith(`${g.name}.`));
      const targets = graph.nodes.filter(
        (t) => !members.includes(t) && members.every((m) => graph.edges.some((e) => e.from === m && e.to === t)),
      );
      return targets.map((to) => ({ group: g.name, to, members }));
    }),
  );

  function sharedPath(group: string, to: string) {
    const b = box(group);
    const t = center(to);
    const x2 = t.x - nodeWidth / 2 - 3;
    const y2 = t.y + nodeHeight / 2;
    const outer = Math.min(b.left, x2) - 30;
    return `M ${b.left} ${b.bottom - 16} C ${outer} ${b.bottom - 16}, ${outer} ${y2}, ${x2} ${y2}`;
  }

  function path(edge: Edge) {
    const a = center(edge.from);
    const b = center(edge.to);
    const rows = layout.places[edge.to].row - layout.places[edge.from].row;
    if (rows > 0) {
      const y1 = a.y + nodeHeight;
      const y2 = b.y - 3;
      const bend = (y2 - y1) * 0.5;
      const bow = rows > 1 && a.x === b.x ? Math.min(60, rows * 10) * (a.x >= width / 2 ? 1 : -1) : 0;
      return `M ${a.x} ${y1} C ${a.x + bow} ${y1 + bend}, ${b.x + bow} ${y2 - bend}, ${b.x} ${y2}`;
    }
    const direction = layout.places[edge.from].column < 0 ? -1 : 1;
    const x1 = a.x + (direction * nodeWidth) / 2;
    const x2 = b.x + (direction * nodeWidth) / 2 + direction * 3;
    const y1 = a.y + nodeHeight / 2;
    const y2 = b.y + nodeHeight / 2;
    const bow = direction * Math.min(side - 10, 24 + Math.abs(rows) * 9);
    const outer = direction > 0 ? Math.max(x1, x2) + bow : Math.min(x1, x2) + bow;
    return `M ${x1} ${y1} C ${outer} ${y1}, ${outer} ${y2}, ${x2} ${y2}`;
  }

  const drawn = $derived(
    graph.edges.filter(
      (e) => e.from !== e.to && (e.from === current || !shared.some((s) => s.to === e.to && s.members.includes(e.from))),
    ),
  );
  const isOut = (e: Edge) => e.from === current;
  const isHovered = (e: Edge) => hoveredTarget !== null && e.from === current && e.to === hoveredTarget;

  const fields = (a: Agent) => {
    const run = (a.state.running ?? {}) as Record<string, unknown>;
    const entries: [string, unknown][] = Object.entries(a).filter(([k]) => k !== "state");
    for (const [k, v] of Object.entries(run)) if (k !== "state") entries.push([`run.${k}`, v]);
    return entries;
  };
  const changed = (key: string, value: unknown) => {
    if (previous === null) return false;
    const before = Object.fromEntries(fields(previous));
    return JSON.stringify(before[key]) !== JSON.stringify(value);
  };
</script>

<div class="machine">
  <figure>
    <svg viewBox="0 0 {width} {height}" role="group" aria-label="Agent states and the events between them">
      <defs>
        <marker id="machine-arrow" viewBox="0 0 8 8" refX="7" refY="4" markerWidth="6" markerHeight="6" orient="auto">
          <path d="M 0 0 L 8 4 L 0 8 z" fill="context-stroke" />
        </marker>
      </defs>

      {#each layout.groups as g (g.name)}
        {@const b = box(g.name)}
        <rect
          class="group"
          class:here={current.startsWith(`${g.name}.`)}
          x={b.left}
          y={b.top}
          width={b.right - b.left}
          height={b.bottom - b.top}
          rx="10"
        />
        <text class="group-label" x={b.left + 10} y={b.top + 14}>{g.name}</text>
      {/each}

      {#each shared as s (`${s.group}>${s.to}`)}
        <path
          d={sharedPath(s.group, s.to)}
          class="edge shared"
          class:out={s.members.includes(current)}
          class:hovered={s.members.includes(current) && hoveredTarget === s.to}
          marker-end="url(#machine-arrow)"
        >
          <title>every {s.group} state → {s.to}</title>
        </path>
      {/each}

      {#each drawn as edge (`${edge.from}>${edge.to}`)}
        <path d={path(edge)} class="edge" class:out={isOut(edge)} class:hovered={isHovered(edge)} marker-end="url(#machine-arrow)">
          <title>{edge.from} → {edge.to}: {edge.events.join(", ")}</title>
        </path>
      {/each}

      {#each graph.nodes as n (n)}
        {@const p = center(n)}
        <g
          class="node"
          class:current={n === current}
          class:target={n === hoveredTarget}
          class:reached={reached.has(n)}
          role="button"
          tabindex="0"
          aria-label="Go to {n}"
          onclick={() => visit(n)}
          onkeydown={(e) => (e.key === "Enter" || e.key === " ") && visit(n)}
          onpointerenter={() => (pointed = n)}
          onpointerleave={() => (pointed = null)}
          onfocus={() => (pointed = n)}
          onblur={() => (pointed = null)}
        >
          <rect x={p.x - nodeWidth / 2} y={p.y} width={nodeWidth} height={nodeHeight} rx="7" />
          {#if lines(n).length > 1}
            <text class="parent" x={p.x} y={p.y + 17}>{lines(n)[0]}</text>
            <text x={p.x} y={p.y + 35}>{lines(n)[1]}</text>
          {:else}
            <text x={p.x} y={p.y + nodeHeight / 2 + 5}>{lines(n)[0]}</text>
          {/if}
        </g>
      {/each}
    </svg>
    <figcaption>
      <p class="about" class:pointed={pointed !== null}>
        <code>{described}</code>
        {notes.states[described]}
      </p>
      <p>
        Select a state to replay the shortest event path to it. Edges from the current state are blue. A dashed edge leaves
        every state in its group.
      </p>
    </figcaption>
  </figure>

  <aside>
    <section>
      <h2>State <code>{current}</code></h2>
      <p class="note">{notes.states[current]}</p>
      <div class="controls">
        <button onclick={reset} disabled={log.length === 0}>Reset</button>
        <label><input type="checkbox" checked={agent.has_jobs} onchange={toggleJobs} /> A background job still runs</label>
      </div>
      <p class="hint">
        The Loop sets this before each event, while a job that the agent started, such as a long shell command, runs.
        An agent that becomes idle with a job running does not report <code>quiesced</code>.
      </p>
    </section>

    <section>
      <h2>Play a run</h2>
      <p class="hint">
        Play steps through a normal run: a prompt, a reply with one tool call, then a reply without calls. Inject a fault
        at any point to see how the machine responds. Each fault is a real event to the real machine.
      </p>
      <div class="controls">
        <button class="icon" onclick={undo} disabled={log.length === 0} title="Step back" aria-label="Step back">
          <Icon name="back" />
        </button>
        <button
          class="icon"
          onclick={toggle}
          disabled={!playing && next === null && !(current === "idle" && play.prompted)}
          title={playing ? "Pause" : current === "idle" && play.prompted ? "Play again" : "Play"}
          aria-label={playing ? "Pause" : current === "idle" && play.prompted ? "Play again" : "Play"}
        >
          <Icon name={playing ? "pause" : "play"} />
        </button>
        <button
          class="icon"
          onclick={advance}
          disabled={playing || next === null}
          title="Step forward"
          aria-label="Step forward"
        >
          <Icon name="forward" />
        </button>
      </div>
      <div class="buttons faults">
        <span class="hint">Inject a fault:</span>
        {#each faults as option (option.index)}
          <button class="fault" onclick={() => apply(option.index)} title={machine.events[option.index]}>
            {notes.faults[machine.events[option.index]]}
          </button>
        {:else}
          <span class="hint">none can happen in this state.</span>
        {/each}
      </div>
    </section>

    {#if last}
      <section>
        <h2>Last step</h2>
        {#if last.label in notes.faults}<p class="fault-name">Fault: {notes.faults[last.label]}</p>{/if}
        <p class="note">
          <code>{last.label}</code>
          {notes.events[group(last.label)]}
        </p>
        {#if last.commands.length}
          <p class="hint">It returned these commands, which the Loop runs:</p>
          <ul class="explained">
            {#each last.commands as command, i (i)}
              <li><code class="command">{command}</code> {notes.commands[group(command)]}</li>
            {/each}
          </ul>
        {:else}
          <p class="hint">It returned no commands.</p>
        {/if}
      </section>
    {/if}

    <section>
      <h2>Events</h2>
      <p class="hint">The agent accepts these events now. Any other event fails an assertion.</p>
      {#each grouped as [name, list] (name)}
        <div class="group-events">
          <code class="event-group">{name}</code>
          <span class="hint">{notes.events[name]}</span>
          <div class="buttons">
            {#each list as option (option.index)}
              {@const to = node(option.step.agent)}
              <button
                onclick={() => apply(option.index)}
                onmouseenter={() => (hovered = option.index)}
                onmouseleave={() => (hovered = null)}
                onfocus={() => (hovered = option.index)}
                onblur={() => (hovered = null)}
                title="{machine.events[option.index]} → {to}{option.step.commands.length ? `: ${option.step.commands.join(', ')}` : ''}"
              >
                {payload(machine.events[option.index]) || "∅"}
                {#if to !== current}<span class="to">→ {short(to)}</span>{/if}
              </button>
            {/each}
          </div>
        </div>
      {/each}
    </section>

    <section>
      <h2>Steps</h2>
      {#if log.length === 0}
        <p class="hint">A new agent. Choose an event to step it.</p>
      {:else}
        <ol class="log">
          {#each log as entry, i (i)}
            <li class:fault={entry.label in notes.faults}>
              <code>{entry.label}</code>
              {#if entry.from !== entry.to}<span class="move">{short(entry.from)} → {short(entry.to)}</span>{/if}
              {#if entry.commands.length}
                <div class="commands">
                  {#each entry.commands as command, j (j)}<code title={notes.commands[group(command)]}>{command}</code>{/each}
                </div>
              {/if}
            </li>
          {/each}
        </ol>
      {/if}
    </section>

    <details open>
      <summary>Counters and flags</summary>
      <dl class="fields">
        {#each fields(agent) as [key, value] (key)}
          <dt>{key}</dt>
          <dd class:changed={changed(key, value)}>{JSON.stringify(value)}</dd>
        {/each}
      </dl>
    </details>
  </aside>
</div>

<style>
  .faults {
    margin-top: 0.6rem;
  }

  button.fault {
    border-color: var(--warn);
    color: var(--warn);
  }

  .fault-name,
  .log li.fault > code {
    color: var(--warn);
    font-weight: 600;
  }

  :global(body:has(main > .machine)) {
    --page-width: 94rem;
  }

  .machine {
    display: grid;
    grid-template-columns: minmax(0, 1.7fr) minmax(0, 1fr);
    gap: 1.5rem;
    align-items: start;
  }

  figure {
    margin: 0;
    position: sticky;
    top: 0.5rem;
  }

  svg {
    width: 100%;
    height: auto;
    max-height: calc(100vh - 10rem);
  }

  figcaption,
  .hint {
    color: var(--muted);
    font-size: 0.85rem;
  }

  .group {
    fill: none;
    stroke: var(--line);
    stroke-dasharray: 4 3;
  }

  .group.here {
    stroke: var(--accent);
  }

  .group-label {
    fill: var(--muted);
    font-size: 14px;
    font-family: ui-monospace, monospace;
  }

  .edge {
    fill: none;
    stroke: var(--muted);
    stroke-width: 1.2;
    opacity: 0.13;
    transition: opacity 0.2s;
  }

  .edge.out {
    stroke: var(--accent);
    opacity: 0.6;
  }

  .edge.hovered {
    stroke-width: 2.5;
    opacity: 1;
  }

  .node {
    cursor: pointer;
    outline: none;
  }

  .node rect {
    fill: var(--node);
    stroke: var(--line);
    transition:
      fill 0.2s,
      stroke 0.2s;
  }

  .node.reached rect {
    stroke: var(--muted);
  }

  .node.target rect {
    stroke: var(--accent);
    stroke-width: 2;
  }

  .node.current rect {
    fill: var(--accent);
    stroke: var(--accent);
  }

  .node text {
    text-anchor: middle;
    font-size: 15px;
    font-family: ui-monospace, monospace;
    fill: var(--fg);
    pointer-events: none;
  }

  .node.current text {
    fill: var(--panel);
    font-weight: 600;
  }

  .node text.parent {
    font-size: 11px;
    fill: var(--muted);
  }

  .node.current text.parent {
    fill: var(--panel);
    font-weight: 400;
  }

  .edge.shared {
    stroke-dasharray: 5 3;
    opacity: 0.35;
  }

  .node:focus-visible rect {
    outline: none;
    stroke: var(--fg);
    stroke-width: 2;
  }

  .about {
    min-height: 3em;
    color: var(--fg);
    font-size: 0.95rem;
    border-left: 3px solid var(--line);
    padding-left: 0.6rem;
    transition: border-color 0.2s;
  }

  .about.pointed {
    border-left-color: var(--accent);
  }

  .note {
    margin: 0 0 0.75rem;
  }

  .explained {
    margin: 0;
    padding-left: 1.1rem;
    font-size: 0.9rem;
  }

  .explained li {
    margin-bottom: 0.3rem;
  }

  .command {
    color: var(--in);
  }

  summary {
    font-weight: 600;
    cursor: pointer;
    margin-bottom: 0.5rem;
  }

  .group-events .hint {
    display: block;
    margin-top: 0.1rem;
  }

  aside {
    display: grid;
    gap: 1.25rem;
  }

  h2 {
    font-size: 1rem;
    margin: 0 0 0.5rem;
  }

  button.icon {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    padding: 0.4rem 0.7rem;
  }

  .controls {
    display: flex;
    flex-wrap: wrap;
    gap: 0.5rem;
    align-items: center;
    margin-bottom: 0.75rem;
    font-size: 0.9rem;
  }

  button {
    font: inherit;
    font-size: 0.85rem;
    color: var(--fg);
    background: var(--panel);
    border: 1px solid var(--line);
    border-radius: 6px;
    padding: 0.25rem 0.55rem;
    cursor: pointer;
  }

  button:hover:not(:disabled),
  button:focus-visible {
    border-color: var(--accent);
  }

  button:disabled {
    opacity: 0.45;
    cursor: default;
  }

  .fields {
    display: grid;
    grid-template-columns: max-content 1fr;
    gap: 0.1rem 0.75rem;
    margin: 0;
    font-size: 0.8rem;
    font-family: ui-monospace, monospace;
  }

  dt {
    color: var(--muted);
  }

  dd {
    margin: 0;
    transition: background 0.3s;
  }

  dd.changed {
    background: color-mix(in srgb, var(--warn) 25%, transparent);
    border-radius: 3px;
  }

  .group-events {
    margin-bottom: 0.6rem;
  }

  .event-group {
    font-size: 0.8rem;
  }

  .buttons {
    display: flex;
    flex-wrap: wrap;
    gap: 0.3rem;
    margin-top: 0.25rem;
  }

  .to {
    color: var(--accent);
    font-size: 0.75rem;
  }

  .log {
    margin: 0;
    padding-left: 1.5rem;
    font-size: 0.85rem;
  }

  .log li {
    margin-bottom: 0.4rem;
  }

  .move {
    color: var(--muted);
    margin-left: 0.4rem;
  }

  .commands {
    display: flex;
    flex-wrap: wrap;
    gap: 0.25rem;
    margin-top: 0.15rem;
  }

  .commands code {
    font-size: 0.75rem;
    color: var(--in);
  }

  @media (max-width: 900px) {
    .machine {
      grid-template-columns: minmax(0, 1fr);
    }

    figure {
      position: static;
    }

    svg {
      max-height: none;
    }
  }
</style>
