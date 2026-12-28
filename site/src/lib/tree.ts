/** An agent in the tree after a call. */
export type Agent = {
  number: number;
  parent: number | null;
  depth: number;
  state: "idle" | "starting" | "running" | "before_end" | "ending";
  stopping: boolean;
  quiescent: boolean;
  /** The jobs of the agent that wait for other agents. */
  jobs: number;
};

/** Outcome returned by a tree operation. */
export type Result =
  | null
  | { spawned: "started" | "stopping" | "agent_limit" | "depth_limit" }
  | { refused: "itself" | "not_below" | "stopping" | "agent_limit" }
  | { stopped: number[] };

/** The tree after a call. */
export type View = { agents: Agent[]; result: Result };

type Exports = {
  memory: WebAssembly.Memory;
  outputPtr(): number;
  reset(depth: number, agents: number): number;
  prompt(agent: number): number;
  message(from: number, to: number, now: number): number;
  spawn(parent: number): number;
  finish(agent: number): number;
  interrupt(agent: number): number;
  stop(agent: number): number;
};

/** Runs the real agent tree of the core. */
export class Tree {
  #exports: Exports;

  constructor(module: WebAssembly.Module) {
    this.#exports = new WebAssembly.Instance(module).exports as unknown as Exports;
  }

  /** Replaces the tree with an idle root and the given limits. */
  reset(depth: number, agents: number): View {
    return this.#view(this.#exports.reset(depth, agents));
  }

  /** The user sends a prompt to `agent`. */
  prompt(agent: number): View {
    return this.#view(this.#exports.prompt(agent));
  }

  /** Agent `from` sends a message to `to`. With `now`, it ends the recipient's step. */
  message(from: number, to: number, now = false): View {
    return this.#view(this.#exports.message(from, to, now ? 1 : 0));
  }

  /** Agent `parent` spawns a child. */
  spawn(parent: number): View {
    return this.#view(this.#exports.spawn(parent));
  }

  /** The model replies to `agent` without tool calls, so its turn ends. */
  finish(agent: number): View {
    return this.#view(this.#exports.finish(agent));
  }

  /** The user interrupts `agent`. */
  interrupt(agent: number): View {
    return this.#view(this.#exports.interrupt(agent));
  }

  /** The user stops `agent`. */
  stop(agent: number): View {
    return this.#view(this.#exports.stop(agent));
  }

  #view(length: number): View {
    const e = this.#exports;
    return JSON.parse(new TextDecoder().decode(new Uint8Array(e.memory.buffer, e.outputPtr(), length)));
  }
}
