import { SvelteMap } from "svelte/reactivity";
import type { Available, ContentResult, Deferred, Part } from "$protocol";
import type { Request } from "./rpc.ts";
import { partKeys } from "./parts.svelte.ts";

/** A converted form of a code block. `data` is base64 for a binary type. */
export interface Render {
  mime: string;
  data: string;
}

/** The page's colors, as the `options` of a request. `roles` maps role names to `#rrggbb`. */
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

/** Receives a result, null when there is none, or undefined when the request fails. */
type Done<T> = (result: T | null | undefined) => void;

interface Job {
  send(): void;
  waiters: Set<Done<any>>;
}

interface Cached {
  result: unknown;
  size: number;
  /** Whether the result is the source itself, which no converter or color changes. */
  fixed: boolean;
}

/** The number of requests that can be open at once. */
const MAX_OPEN = 4;
const MAX_CACHED = 64;
const MAX_CACHED_CHARS = 16 << 20;

/**
 * Requests converted code blocks and deferred content from one core. Sends equal
 * requests once. Caches recent results.
 */
export class Conversions {
  /** The languages with converters, in lowercase. */
  languages = $state.raw<ReadonlySet<string>>(new Set());
  /** Changes when the converters may have changed. */
  generation = $state(0);
  readonly #request: Request;
  readonly #live: () => boolean;
  readonly #cache = new Map<string, Cached>();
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

  /** Discards the converted results, since the converters may have changed. */
  renew() {
    for (const [key, { size, fixed }] of this.#cache) {
      if (fixed) continue;
      this.#cache.delete(key);
      this.#cachedChars -= size;
    }
    this.#waiting.clear();
    this.#open.clear();
    this.generation += 1;
  }

  /**
   * Calls `done` with the converted form of `block`, before it returns when the
   * form is cached. The returned function cancels the call.
   */
  convert({ agent, language, text, colors }: Block, done: Done<Render>): () => void {
    const key = JSON.stringify([agent, language, text, colors]);
    if (this.#recall(key, done)) return () => {};
    const args = { lang: language, data: text, options: colors };
    return this.#ask(key, done, (settle) => {
      this.#request("action_run", { agent, name: "convert", args }, (result, error) => {
        settle(error ? undefined : result ?? null);
        return true;
      });
    });
  }

  /** Like `convert`, for the deferred content of a part. */
  read({ id, mime }: Pick<Deferred, "id" | "mime">, colors: Colors, done: Done<ContentResult>): () => void {
    const source = JSON.stringify([id]);
    const key = JSON.stringify([id, colors]);
    if (this.#recall(source, done) || this.#recall(key, done)) return () => {};
    return this.#ask(key, done, (settle) => {
      this.#request("content_read", { id, options: colors }, (result, error) => {
        settle(error ? undefined : result ?? null, result?.mime === mime ? source : undefined);
        return true;
      });
    });
  }

  #recall(key: string, done: Done<any>): boolean {
    const cached = this.#cache.get(key);
    if (!cached) return false;
    this.#cache.delete(key);
    this.#cache.set(key, cached);
    done(cached.result);
    return true;
  }

  /** `send` can pass the key of a result that `renew` keeps. */
  #ask(key: string, done: Done<any>, send: (settle: (result: unknown, fixedKey?: string) => void) => void): () => void {
    let job = this.#open.get(key) ?? this.#waiting.get(key);
    if (!job) {
      job = { waiters: new Set(), send: () => send((result, fixedKey) => this.#settle(key, job!, result, fixedKey)) };
      this.#waiting.set(key, job);
    }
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
      job.send();
    }
  }

  #settle(key: string, job: Job, result: unknown, fixedKey?: string) {
    if (this.#open.get(key) !== job) return;
    this.#open.delete(key);
    if (result !== undefined) this.#keep(fixedKey ?? key, result, fixedKey !== undefined);
    for (const done of job.waiters) done(result);
    this.#send();
  }

  #keep(key: string, result: unknown, fixed: boolean) {
    this.#cachedChars -= this.#cache.get(key)?.size ?? 0;
    this.#cache.delete(key);
    const size = key.length + sizeOf(result);
    this.#cache.set(key, { result, size, fixed });
    this.#cachedChars += size;
    for (const [oldest, cached] of this.#cache) {
      if (this.#cache.size <= MAX_CACHED && this.#cachedChars <= MAX_CACHED_CHARS) break;
      this.#cache.delete(oldest);
      this.#cachedChars -= cached.size;
    }
  }
}

function sizeOf(result: unknown): number {
  const { data, value } = (result ?? {}) as Partial<Render & ContentResult>;
  const content = data ?? value ?? "";
  return typeof content === "string" ? content.length : JSON.stringify(content).length;
}

/** The latest deferred content of each part in one body, by the part's key. */
export class Renders {
  readonly #latest = new SvelteMap<string, { id: string; result: ContentResult | null }>();

  /**
   * Records the result of a request for the content with `id`. A failed request
   * is undefined, which keeps an earlier result for the same ID.
   */
  settle(key: string, id: string, result: ContentResult | null | undefined) {
    if (result === undefined && this.#latest.get(key)?.id === id) return;
    this.#latest.set(key, { id, result: result ?? null });
  }

  /** Drops the content of parts that `parts` does not have. */
  retain(parts: Part[]) {
    const keys = partKeys(parts);
    for (const key of [...this.#latest.keys()]) if (!keys.has(key)) this.#latest.delete(key);
  }

  /**
   * The part with its deferred content in place of its bundle, or the part as
   * is without a result. The last result shows until `settle` replaces it.
   */
  shown(key: string, part: Part): Part {
    const result = part.deferred && this.#latest.get(key)?.result;
    if (!result) return part;
    const { mime, value } = result;
    const caption = part.bundle?.["text/plain"];
    const framed = mime.startsWith("image/") || mime === "text/html";
    const captioned = framed && !!caption && caption !== `[${part.deferred!.mime}]`;
    return { ...part, bundle: { ...(captioned ? { "text/plain": caption } : {}), [mime]: value } };
  }
}
