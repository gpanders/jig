/** An agent as the WebAssembly module writes it. */
export type Agent = {
  state: Record<string, unknown>;
  queued: number;
  events: number;
  continues: number;
  has_jobs: boolean;
  held: boolean;
  compacting: boolean;
  resume_pending: boolean;
  reported_quiescent: boolean;
  interrupted: boolean;
  waiting_for_user: boolean;
  stopping: boolean;
  pausing: boolean;
  paused_for_restart: boolean;
  out_of_memory: boolean;
  max_retries: number;
};

/** The agent after an event and the commands that the event returned. */
export type Step = { agent: Agent; commands: string[] };

type Exports = {
  memory: WebAssembly.Memory;
  outputPtr(): number;
  agentPtr(): number;
  agentSize(): number;
  eventCount(): number;
  eventLabel(index: number): number;
  stateCount(): number;
  stateName(index: number): number;
  agentJson(): number;
  reset(): void;
  setJobs(running: number): void;
  step(index: number): number;
};

const decoder = new TextDecoder();

/** Runs the real agent state machine from the compiled module. */
export class Machine {
  readonly events: string[];
  /** The agent states, in declaration order. */
  readonly states: string[];
  #module: WebAssembly.Module;
  #exports: Exports;

  constructor(module: WebAssembly.Module) {
    this.#module = module;
    this.#exports = this.#instance();
    this.events = Array.from({ length: this.#exports.eventCount() }, (_, i) => this.#text(this.#exports.eventLabel(i)));
    this.states = Array.from({ length: this.#exports.stateCount() }, (_, i) => this.#text(this.#exports.stateName(i)));
  }

  agent(): Agent {
    return JSON.parse(this.#text(this.#exports.agentJson()));
  }

  /** Handles event `index`. Returns null and keeps the agent when the agent does not accept the event. */
  step(index: number): Step | null {
    const before = this.save();
    try {
      return JSON.parse(this.#text(this.#exports.step(index)));
    } catch (error) {
      if (!(error instanceof WebAssembly.RuntimeError)) throw error;
      this.#exports = this.#instance();
      this.load(before);
      return null;
    }
  }

  /** Returns each event that the agent accepts in its current state, with the step it would take. */
  options(): { index: number; step: Step }[] {
    const before = this.save();
    const options = this.events.flatMap((_, index) => {
      const step = this.step(index);
      this.load(before);
      return step === null ? [] : [{ index, step }];
    });
    return options;
  }

  save(): Uint8Array {
    const e = this.#exports;
    return new Uint8Array(e.memory.buffer, e.agentPtr(), e.agentSize()).slice();
  }

  load(bytes: Uint8Array) {
    const e = this.#exports;
    new Uint8Array(e.memory.buffer, e.agentPtr(), e.agentSize()).set(bytes);
  }

  reset() {
    this.#exports.reset();
  }

  setJobs(running: boolean) {
    this.#exports.setJobs(running ? 1 : 0);
  }

  #instance(): Exports {
    return new WebAssembly.Instance(this.#module).exports as unknown as Exports;
  }

  #text(length: number) {
    const e = this.#exports;
    return decoder.decode(new Uint8Array(e.memory.buffer, e.outputPtr(), length));
  }
}

/** Names the state of `agent`: the agent state, and inside a run the run state and its kind or step. */
export function node(agent: Agent): string {
  const [tag] = Object.keys(agent.state);
  if (tag !== "running") return tag;
  const run = (agent.state.running as { state: Record<string, unknown> }).state;
  const [runTag] = Object.keys(run);
  const value = run[runTag];
  if (typeof value === "string") return `running.${runTag}.${value}`;
  if (runTag === "calling") return `running.calling.${(value as { step: string }).step}`;
  return `running.${runTag}`;
}

/** The event group of a label: its tag path without the payload. */
export const group = (label: string) => label.split(" ")[0];

export type Edge = { from: string; to: string; events: string[] };

/**
 * The states reached from a new agent, the events between them, the shortest
 * event path to each state and the command groups that the steps returned.
 */
export type Graph = { nodes: string[]; edges: Edge[]; paths: Record<string, number[]>; commands: string[] };

const flags: (keyof Agent)[] = [
  "has_jobs",
  "held",
  "compacting",
  "resume_pending",
  "interrupted",
  "waiting_for_user",
  "stopping",
  "pausing",
  "paused_for_restart",
  "out_of_memory",
];

/** Limits the counters and the flags set at once, so the search stays finite and reaches deep states. */
const bounded = (agent: Agent) =>
  agent.queued <= 2 &&
  agent.events <= 2 &&
  agent.continues <= 2 &&
  ((agent.state.running as { retries?: number } | undefined)?.retries ?? 0) <= 1 &&
  flags.filter((flag) => agent[flag] === true).length <= 1;

/** Searches breadth first from a new agent over at most `limit` distinct agents. */
export function explore(machine: Machine, limit: number): Graph {
  machine.reset();
  const start = { bytes: machine.save(), path: [] as number[] };
  const seen = new Set([JSON.stringify(machine.agent())]);
  const queue = [start];
  const paths: Record<string, number[]> = { [node(machine.agent())]: [] };
  const edges = new Map<string, Edge>();
  const commands = new Set<string>();

  for (let head = 0; head < queue.length; head++) {
    const { bytes, path } = queue[head];
    machine.load(bytes);
    const before = machine.agent();
    const from = node(before);
    const key = JSON.stringify(before);

    for (let i = 0; i < machine.events.length; i++) {
      machine.load(bytes);
      const step = machine.step(i);
      if (step === null) continue;
      for (const command of step.commands) commands.add(group(command));
      const after = JSON.stringify(step.agent);
      if (after === key && step.commands.length === 0) continue;

      const to = node(step.agent);
      const id = `${from}>${to}`;
      const edge = edges.get(id) ?? { from, to, events: [] };
      edges.set(id, edge);
      if (!edge.events.includes(group(machine.events[i]))) edge.events.push(group(machine.events[i]));
      paths[to] ??= [...path, i];

      if (seen.has(after) || !bounded(step.agent) || seen.size >= limit) continue;
      seen.add(after);
      queue.push({ bytes: machine.save(), path: [...path, i] });
    }
  }

  machine.reset();
  return { nodes: Object.keys(paths), edges: [...edges.values()], paths, commands: [...commands] };
}

/** A state's row and its column offset from the centre line. */
export type Place = { row: number; column: number };

/** The rows of a state whose inner states are drawn inside it. */
export type Group = { name: string; top: number; bottom: number };

export type Layout = { places: Record<string, Place>; groups: Group[]; rows: number; width: number };

/**
 * Places the agent states top to bottom in declaration order. The inner
 * states of an agent state get rows by their longest forward path from the
 * first one reached, and each row is ordered by the columns of the states
 * that lead to it.
 */
export function layout(graph: Graph, states: string[]): Layout {
  const places: Record<string, Place> = {};
  const groups: Group[] = [];
  let row = 0;
  let width = 1;

  for (const state of states) {
    const inner = graph.nodes.filter((n) => n.startsWith(`${state}.`));
    if (inner.length === 0) {
      if (graph.nodes.includes(state)) places[state] = { row: row++, column: 0 };
      continue;
    }

    const layers = layered(inner, graph.edges);
    const top = row;
    let previous: string[] = [];
    for (const layer of layers) {
      const column = (n: string) => {
        const sources = graph.edges.filter((e) => e.to === n && previous.includes(e.from) && e.from !== n);
        if (sources.length === 0) return 0;
        return sources.reduce((sum, e) => sum + places[e.from].column, 0) / sources.length;
      };
      const ordered = layer.toSorted((a, b) => column(a) - column(b) || a.localeCompare(b));
      ordered.forEach((n, i) => (places[n] = { row, column: i - (ordered.length - 1) / 2 }));
      width = Math.max(width, ordered.length);
      previous = ordered;
      row++;
    }
    groups.push({ name: state, top, bottom: row - 1 });
  }

  return { places, groups, rows: row, width };
}

function layered(nodes: string[], edges: Edge[]): string[][] {
  const next = new Map(nodes.map((n) => [n, edges.filter((e) => e.from === n && e.to !== n && nodes.includes(e.to)).map((e) => e.to)]));
  const forward: [string, string][] = [];
  const visiting = new Set<string>();
  const done = new Set<string>();
  const visit = (n: string) => {
    visiting.add(n);
    for (const to of next.get(n)!) {
      if (visiting.has(to)) continue;
      forward.push([n, to]);
      if (!done.has(to)) visit(to);
    }
    visiting.delete(n);
    done.add(n);
  };
  for (const n of nodes) if (!done.has(n)) visit(n);

  const depth = new Map<string, number>();
  const depthOf = (n: string): number => {
    const known = depth.get(n);
    if (known !== undefined) return known;
    const before = forward.filter(([, to]) => to === n).map(([from]) => depthOf(from));
    const value = before.length === 0 ? 0 : Math.max(...before) + 1;
    depth.set(n, value);
    return value;
  };
  const layers: string[][] = [];
  for (const n of nodes) (layers[depthOf(n)] ??= []).push(n);
  return layers;
}

/** Progress through a normal run: whether the prompt was sent, and how many replies streamed. */
export type Play = { prompted: boolean; replies: number };

/** Updates `play` after event `label` was handled. */
export function record(play: Play, label: string) {
  if (group(label) === "prompted") play.prompted = true;
  if (group(label) === "run.streamed.finished") play.replies++;
}

const reply = (calls: number) =>
  `run.streamed.finished {reason: ${calls ? "tool_calls" : "stop"}, calls: ${calls}, events_pending: false}`;

/**
 * Returns the event that continues a normal run: one prompt, a reply with
 * one tool call, then a reply without calls. Returns null when the run is
 * over or the agent does not accept the next event.
 */
export function normal(machine: Machine, play: Play): number | null {
  const state = node(machine.agent());
  const label = ((): string | null => {
    if (state === "idle") return play.prompted ? null : "prompted 1";
    if (state === "starting") return "hooks_ran.start";
    if (state === "before_end") return "hooks_ran.before_end 0";
    if (state === "ending") return "hooks_ran.end";
    if (state.startsWith("running.compacting")) return "run.compacted ok";
    if (state.startsWith("running.ending_turn")) return "run.turn_ended";
    const labels: Record<string, string> = {
      "running.waiting_model": "run.model.ready {over_limit: false}",
      "running.waiting_tools": "run.tools_ready",
      "running.preparing": "run.prepared",
      "running.streaming": reply(play.replies === 0 ? 1 : 0),
      "running.retrying": "run.retried",
      "running.calling.checking": "run.checked",
      "running.calling.running": "run.ran",
      "running.calling.changing": "run.called 1",
    };
    return labels[state] ?? null;
  })();
  if (label === null) return null;
  const index = machine.events.indexOf(label);
  const before = machine.save();
  const accepted = machine.step(index) !== null;
  machine.load(before);
  return accepted ? index : null;
}
