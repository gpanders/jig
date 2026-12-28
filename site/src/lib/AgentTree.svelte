<script lang="ts">
  import { onMount } from "svelte";
  import wasm from "$treeWasm?url";
  import { Tree, type Agent, type View } from "./tree.ts";
  import Icon from "./Icon.svelte";

  type Step = {
    text: string;
    call: string;
    run: (tree: Tree) => View;
    arrow?: { from: number | "user"; to: number };
  };

  const depthLimit = 2;
  const steps: Step[] = [
    {
      text: "The user sends a prompt. The root starts a turn.",
      call: "prompt(0)",
      run: (t) => t.prompt(0),
      arrow: { from: "user", to: 0 },
    },
    {
      text: "The root spawns agent 1. A job of the root waits for agent 1. The root continues.",
      call: "spawn(0)",
      run: (t) => t.spawn(0),
      arrow: { from: 0, to: 1 },
    },
    {
      text: "The root spawns agent 2 and opens a second job. Both children run at the same time.",
      call: "spawn(0)",
      run: (t) => t.spawn(0),
      arrow: { from: 0, to: 2 },
    },
    {
      text: "The root ends its step. It is idle, but not quiescent, because its two jobs still run.",
      call: "finish(0)",
      run: (t) => t.finish(0),
    },
    {
      text: "Agent 2 spawns agent 3, two levels below the root. A job of agent 2 waits for agent 3.",
      call: "spawn(2)",
      run: (t) => t.spawn(2),
      arrow: { from: 2, to: 3 },
    },
    {
      text: `Agent 3 tries to spawn an agent. The depth limit is ${depthLimit}, so the tree refuses.`,
      call: "spawn(3)",
      run: (t) => t.spawn(3),
    },
    {
      text: "Agent 1 tries to interrupt its sibling, agent 2. Only an ancestor may interrupt, so the tree refuses. A plain message would be delivered.",
      call: "message(1, 2, now)",
      run: (t) => t.message(1, 2, true),
    },
    {
      text: "Agent 1 finishes its turn and becomes quiescent. Its job ends, and the result starts a turn of the root.",
      call: "finish(1)",
      run: (t) => t.finish(1),
    },
    {
      text: "The root sends agent 1 more work in a new job. Agent 1 runs again with the same conversation.",
      call: "message(0, 1)",
      run: (t) => t.message(0, 1),
      arrow: { from: 0, to: 1 },
    },
    {
      text: "The user interrupts agent 2. Only its turn ends. Agent 2 is idle, but not quiescent, because its job still waits for agent 3.",
      call: "interrupt(2)",
      run: (t) => t.interrupt(2),
      arrow: { from: "user", to: 2 },
    },
    {
      text: "The user stops the root. The stop ends the turn of the root and of every busy agent below it, and stops their jobs. The whole tree becomes quiescent.",
      call: "stop(0)",
      run: (t) => t.stop(0),
      arrow: { from: "user", to: 0 },
    },
  ];

  const places: Record<number | "user", { x: number; y: number }> = {
    user: { x: 260, y: 30 },
    0: { x: 260, y: 110 },
    1: { x: 140, y: 190 },
    2: { x: 380, y: 190 },
    3: { x: 380, y: 270 },
  };

  let tree: Tree | null = null;
  let failed = $state(false);
  let index = $state(0);
  let view = $state<View | null>(null);

  onMount(() => {
    WebAssembly.compileStreaming(fetch(wasm)).then(
      (module) => {
        tree = new Tree(module);
        show(0);
      },
      () => (failed = true),
    );
  });

  function show(to: number) {
    if (!tree) return;
    let shown = tree.reset(depthLimit, 64);
    for (const step of steps.slice(0, to + 1)) shown = step.run(tree);
    index = to;
    view = shown;
  }

  const step = $derived(steps[index]);

  function label(agent: Agent) {
    if (agent.stopping) return "stopping";
    if (agent.quiescent) return "quiescent";
    return agent.state;
  }

  function detail(agent: Agent) {
    if (agent.jobs === 0) return label(agent);
    return `${label(agent)} · ${agent.jobs} ${agent.jobs === 1 ? "job" : "jobs"}`;
  }

  function result(view: View) {
    const r = view.result;
    if (r === null) return "";
    if ("spawned" in r) return `spawn returned ${r.spawned}`;
    if ("refused" in r) return `refused: ${r.refused}`;
    return r.stopped.length === 0 ? "stopped no agents" : `stopped agents ${r.stopped.join(", ")}`;
  }

  function line(from: number | "user", to: number) {
    const a = places[from];
    const b = places[to];
    const down = b.y > a.y;
    return { x1: a.x, y1: a.y + (down ? 18 : -18), x2: b.x, y2: b.y + (down ? -18 : 18) };
  }
</script>

<figure class="tree">
  <div class="controls">
    <button
      class="icon"
      onclick={() => show(index - 1)}
      disabled={!view || index === 0}
      title="Step back"
      aria-label="Step back"
    >
      <Icon name="back" />
    </button>
    <button
      class="icon"
      onclick={() => show(index + 1)}
      disabled={!view || index === steps.length - 1}
      title="Step forward"
      aria-label="Step forward"
    >
      <Icon name="forward" />
    </button>
    <button onclick={() => show(0)} disabled={!view || index === 0}>Reset</button>
    <span class="count">Step {index + 1} of {steps.length}</span>
  </div>

  {#if failed}
    <p class="none">The figure could not load its WebAssembly module.</p>
  {:else if view}
    <div class="stage">
      <svg viewBox="0 0 520 300" role="img" aria-label="The agent tree at step {index + 1}">
        <defs>
          <marker id="send" viewBox="0 0 8 8" refX="7" refY="4" markerWidth="7" markerHeight="7" orient="auto">
            <path d="M0 0L8 4L0 8z" fill="var(--accent)" />
          </marker>
        </defs>

        {#each view.agents as agent (agent.number)}
          {@const l = line(agent.parent ?? "user", agent.number)}
          <line class="edge" x1={l.x1} y1={l.y1} x2={l.x2} y2={l.y2} />
        {/each}

        {#if step.arrow}
          {@const l = line(step.arrow.from, step.arrow.to)}
          <line class="arrow" x1={l.x1 - 10} y1={l.y1} x2={l.x2 - 10} y2={l.y2} marker-end="url(#send)" />
        {/if}

        <g class="node user" transform="translate({places.user.x - 55} {places.user.y - 18})">
          <rect width="110" height="36" rx="8" />
          <text x="55" y="23">User</text>
        </g>
        {#each view.agents as agent (agent.number)}
          {@const place = places[agent.number]}
          <g class="node {label(agent)}" transform="translate({place.x - 55} {place.y - 18})">
            <rect width="110" height="36" rx="8" />
            <text x="55" y="15">{agent.number === 0 ? "Root" : `Agent ${agent.number}`}</text>
            <text class="state" x="55" y="29">{detail(agent)}</text>
          </g>
        {/each}
      </svg>

      <div class="calls">
        <h4>Call</h4>
        <p><code>{step.call}</code></p>
        {#if result(view)}<p class="result">{result(view)}</p>{/if}
        <h4>Agents</h4>
        <ul>
          {#each view.agents as agent (agent.number)}
            <li>
              <span>{agent.number === 0 ? "Root" : `Agent ${agent.number}`}</span>
              <span>depth {agent.depth}</span>
              <span class={label(agent)}>{detail(agent)}</span>
            </li>
          {/each}
        </ul>
      </div>
    </div>

    <figcaption aria-live="polite">{step.text}</figcaption>
  {/if}
</figure>

<style>
  .tree {
    margin: 0;
    border: 1px solid var(--line);
    border-radius: 8px;
    background: var(--panel);
    padding: 0.75rem 1rem 1rem;
  }

  .controls {
    display: flex;
    align-items: center;
    gap: 0.5rem;
    flex-wrap: wrap;
  }

  .count {
    color: var(--muted);
    font-size: 0.85rem;
    margin-left: auto;
  }

  .stage {
    display: grid;
    grid-template-columns: minmax(0, 1fr) 13rem;
    gap: 1rem;
    align-items: start;
    margin-top: 0.75rem;
  }

  svg {
    width: 100%;
    height: auto;
  }

  .edge {
    stroke: var(--line);
    stroke-width: 2;
  }

  .arrow {
    stroke: var(--accent);
    stroke-width: 2;
  }

  .node rect {
    fill: var(--node);
    stroke: var(--line);
    stroke-width: 1.5;
    transition:
      fill 0.2s,
      stroke 0.2s;
  }

  .node.running rect,
  .node.starting rect,
  .node.before_end rect,
  .node.ending rect {
    stroke: var(--accent);
    fill: color-mix(in srgb, var(--accent) 14%, var(--panel));
  }

  .node.stopping rect {
    stroke: var(--warn);
  }

  .node text {
    fill: var(--fg);
    font-size: 13px;
    font-weight: 600;
    text-anchor: middle;
  }

  .node text.state {
    fill: var(--muted);
    font-size: 11px;
    font-weight: 400;
  }

  .calls h4 {
    margin: 0 0 0.4rem;
    font-size: 0.85rem;
  }

  .calls p {
    margin: 0 0 0.75rem;
    font-size: 0.85rem;
  }

  .calls .result {
    color: var(--warn);
  }

  .calls ul {
    list-style: none;
    margin: 0;
    padding: 0;
    font-size: 0.85rem;
  }

  .calls li {
    display: grid;
    grid-template-columns: 1fr auto auto;
    gap: 0.5rem;
    padding: 0.25rem 0;
    border-bottom: 1px solid var(--line);
  }

  .calls li span:not(:first-child) {
    color: var(--muted);
  }

  .calls li span.running {
    color: var(--accent);
  }

  .none {
    margin: 0.75rem 0 0;
    color: var(--muted);
    font-size: 0.85rem;
  }

  figcaption {
    margin-top: 0.75rem;
    min-height: 3em;
  }

  @media (max-width: 600px) {
    .stage {
      grid-template-columns: 1fr;
    }
  }
</style>
