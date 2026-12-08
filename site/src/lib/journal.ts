/** The result of one crash run of the journal module. */
export type Outcome = {
  /** Whether the journal file was created before the crash. */
  created: boolean;
  /** The prompts that the journal acknowledged before the crash. */
  written: string[];
  /** Whether every write finished before the crash point. */
  finished: boolean;
  /** The journal file as the restarted disk holds it. */
  file: string | null;
  /** The prompts that the journal kept when it was opened again. */
  kept: string[];
  /** The first line that is not valid, or 0. */
  damage: number;
  open_error: string | null;
  trace: string;
};

/** What a crash did to a write that was not synced. */
export type Fate = "lost" | "torn" | "reordered" | "landed";

/** A disk operation of the journal, from the trace. */
export type Op = {
  /** The position among the operations after the crash was armed, from 1. */
  index: number;
  kind: string;
  path: string;
  offset?: number;
  len?: number;
  fate?: Fate;
};

export const sectorSize = 16;

type Exports = {
  memory: WebAssembly.Memory;
  outputPtr(): number;
  crash(seed: bigint, ops: bigint, percent: number): number;
  promptCount(): number;
};

/** Runs the real session journal on a simulated disk that loses power. */
export class Disk {
  #exports: Exports;

  constructor(module: WebAssembly.Module) {
    this.#exports = new WebAssembly.Instance(module).exports as unknown as Exports;
  }

  /**
   * Writes the prompts, loses power after `ops` disk operations, restarts
   * and opens the journal. Each fault of the crash happens with `percent`
   * chance. At 0 the restarted disk holds the file as the process saw it.
   */
  crash(seed: number, ops: number, percent = 50): Outcome {
    const e = this.#exports;
    const length = e.crash(BigInt(seed), BigInt(ops), percent);
    return JSON.parse(new TextDecoder().decode(new Uint8Array(e.memory.buffer, e.outputPtr(), length)));
  }
}

const fields = (line: string) =>
  Object.fromEntries([...line.matchAll(/(\w+)=(\S+)/g)].map((m) => [m[1], m[2]])) as Record<string, string>;

/** Returns the disk operations after the crash was armed, with the fate of each write that the crash changed. */
export function operations(trace: string): Op[] {
  const lines = trace.split("\n").map((line) => line.replace(/^event=\d+ /, ""));
  const armed = lines.findIndex((l) => l.startsWith("disk.fault kind=armed_crash after_ops="));
  const fates = new Map<number, Fate>();
  for (const line of lines.filter((l) => l.startsWith("disk.crash_write "))) {
    const f = fields(line);
    fates.set(Number(f.op), f.result as Fate);
  }

  const ops: Op[] = [];
  let first: number | null = null;
  for (const line of lines.slice(armed + 1)) {
    if (line.startsWith("disk.crash ") || line.startsWith("disk.fault kind=armed_crash fired")) break;
    const match = /^disk\.(\w+) op=(\d+) /.exec(line);
    if (!match) continue;
    const f = fields(line);
    const op = Number(match[2]);
    first ??= op;
    ops.push({
      index: op - first + 1,
      kind: match[1],
      path: f.path,
      offset: f.offset === undefined ? undefined : Number(f.offset),
      len: f.len === undefined ? undefined : Number(f.len),
      fate: fates.get(op),
    });
  }

  return ops;
}

/** Whether the outcome meets the journal's promise: a created session opens again and keeps every acknowledged prompt. */
export function holds(outcome: Outcome): boolean {
  if (!outcome.created) return true;
  return outcome.open_error === null && outcome.written.every((prompt, i) => outcome.kept[i] === prompt);
}
