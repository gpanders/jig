/** A message that `put` can queue. */
export type Kind =
  | "text"
  | "thinking"
  | "tool_one"
  | "tool_two"
  | "activity"
  | "response"
  | "messages_dropped";

const kinds: Kind[] = [
  "text",
  "thinking",
  "tool_one",
  "tool_two",
  "activity",
  "response",
  "messages_dropped",
];

/** A queued message. */
export type Queued = {
  tag: string;
  text: string;
  /** Whether the message is outside the byte limit, as `messages_dropped` is. */
  exempt: boolean;
  /** The bytes that count toward the limit. */
  bytes: number;
  size: number;
};

export type News = "stale" | "gone" | "marked" | "gave_up";

/** The outbox after a call. */
export type View = {
  limit: number;
  bytes: number;
  queued: number;
  /** The queued bytes at which the outbox gives up on the client. */
  hard: number;
  /** Whether the client missed messages and needs the current state. */
  stale: boolean;
  gave_up: boolean;
  queue: Queued[];
  /** The messages that went to the client. */
  sent: { tag: string; text: string }[];
  news: News[];
};

type Exports = {
  memory: WebAssembly.Memory;
  outputPtr(): number;
  reset(limit: number): number;
  put(kind: number, times: number): number;
  read(): number;
};

/** Runs the real per-connection outbox of the core. */
export class Outbox {
  #exports: Exports;

  constructor(module: WebAssembly.Module, limit: number) {
    this.#exports = new WebAssembly.Instance(module)
      .exports as unknown as Exports;
    this.reset(limit);
  }

  reset(limit: number): View {
    return this.#view(this.#exports.reset(limit));
  }

  /** Queues `times` messages of `kind`, as the core does without waiting. */
  put(kind: Kind, times = 1): View {
    return this.#view(this.#exports.put(kinds.indexOf(kind), times));
  }

  /** Sends every queued message to the client, as the writer task does. */
  read(): View {
    return this.#view(this.#exports.read());
  }

  #view(length: number): View {
    const e = this.#exports;
    return JSON.parse(
      new TextDecoder().decode(
        new Uint8Array(e.memory.buffer, e.outputPtr(), length),
      ),
    );
  }
}
