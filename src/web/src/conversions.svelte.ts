import type { Available } from "$protocol";
import type { Request } from "./rpc.ts";

/** A converted form of a code block. `data` is base64 for a binary type. */
export interface Render {
  mime: string;
  data: string;
}

/** The page's colors, as the `options` of a `convert` request. `roles` maps role names to `#rrggbb`. */
export interface Colors {
  theme_mode: "dark" | "light";
  roles: Record<string, string>;
}

export interface Block {
  /** The agent whose text holds the block, or the session's ID. */
  agent: string;
  language: string;
  text: string;
  colors: Colors;
}

/** Receives a render, null when no converter returns one, or undefined when the request fails. */
type Done = (render: Render | null | undefined) => void;

interface Job {
  block: Block;
  waiters: Set<Done>;
}

/** The number of requests that can be open at once. */
const MAX_OPEN = 4;
const MAX_CACHED = 64;
const MAX_CACHED_CHARS = 16 << 20;

/** Requests converted forms of code blocks from one core. Equal blocks share a request, and recent renders are cached. */
export class Conversions {
  /** The languages with converters, in lowercase. */
  languages = $state.raw<ReadonlySet<string>>(new Set());
  /** Changes when the converters may have changed. */
  generation = $state(0);
  readonly #request: Request;
  readonly #live: () => boolean;
  readonly #cache = new Map<string, Render | null>();
  #cachedChars = 0;
  readonly #waiting = new Map<string, Job>();
  readonly #open = new Map<string, Job>();

  constructor(request: Request, live: () => boolean) {
    this.#request = request;
    this.#live = live;
  }

  /** Updates the languages from an agent's action list. */
  listed(actions: readonly Available[]) {
    const param = actions.find((action) => action.name === "convert")?.params.find(({ name }) => name === "lang");
    const languages = new Set(param?.options.map(({ label }) => label.toLowerCase()));
    if (languages.size === this.languages.size && [...languages].every((name) => this.languages.has(name))) return;
    this.languages = languages;
    this.renew();
  }

  /** Discards the cached renders, since the converters may have changed. */
  renew() {
    this.#cache.clear();
    this.#cachedChars = 0;
    this.#waiting.clear();
    this.#open.clear();
    this.generation += 1;
  }

  /**
   * Calls `done` with the converted form of `block`, before it returns when the
   * form is cached. The returned function cancels the call.
   */
  convert(block: Block, done: Done): () => void {
    const key = JSON.stringify([block.agent, block.language, block.text, block.colors]);
    const cached = this.#cache.get(key);
    if (cached !== undefined) {
      this.#cache.delete(key);
      this.#cache.set(key, cached);
      done(cached);
      return () => {};
    }
    let job = this.#open.get(key) ?? this.#waiting.get(key);
    if (!job) this.#waiting.set(key, (job = { block, waiters: new Set() }));
    const { waiters } = job;
    waiters.add(done);
    this.#send();
    return () => {
      waiters.delete(done);
      if (waiters.size === 0 && this.#waiting.get(key)?.waiters === waiters) this.#waiting.delete(key);
    };
  }

  #send() {
    if (!this.#live()) return;
    for (const [key, job] of this.#waiting) {
      if (this.#open.size >= MAX_OPEN) return;
      this.#waiting.delete(key);
      this.#open.set(key, job);
      const { agent, language, text, colors } = job.block;
      const args = { lang: language, data: text, options: colors };
      this.#request("action_run", { agent, name: "convert", args }, (result, error) => {
        this.#settle(key, job, error ? undefined : ((result as Render | null | undefined) ?? null));
        return true;
      });
    }
  }

  #settle(key: string, job: Job, render: Render | null | undefined) {
    if (this.#open.get(key) !== job) return;
    this.#open.delete(key);
    if (render !== undefined) this.#keep(key, render);
    for (const done of job.waiters) done(render);
    this.#send();
  }

  #keep(key: string, render: Render | null) {
    this.#cache.set(key, render);
    this.#cachedChars += sizeOf(key, render);
    for (const [oldest, value] of this.#cache) {
      if (this.#cache.size <= MAX_CACHED && this.#cachedChars <= MAX_CACHED_CHARS) break;
      this.#cache.delete(oldest);
      this.#cachedChars -= sizeOf(oldest, value);
    }
  }
}

function sizeOf(key: string, render: Render | null): number {
  return key.length + (render?.data.length ?? 0);
}
