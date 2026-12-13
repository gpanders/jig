import type { ErrorCode, Notifications, Requests, Results } from "$protocol";
import { token } from "./state.svelte.ts";

export interface RpcError {
  code: ErrorCode | (string & {});
  message?: string;
}

export type Response = { id: number; result?: unknown; error?: RpcError };

/** A notification from the core, for the agent named by `agent` when set. */
export type Notification = {
  [M in keyof Notifications]: { method: M; params: Notifications[M]; agent?: string };
}[keyof Notifications];

type Done<M extends keyof Requests> = (result: Results[M] | undefined, error?: RpcError) => boolean | void;

/** Sends a request to a core and calls `done` with its response. Returns the request's ID. */
export type Request = <M extends keyof Requests>(
  method: M,
  ...[params, done]: Requests[M] extends null ? [params?: undefined, done?: Done<M>] : [params: Requests[M], done?: Done<M>]
) => number;

interface Pending {
  method: string;
  done?: (result: unknown, error?: RpcError) => boolean | void;
}

/** The ID of the attach request that opening the event stream sends. */
export const ATTACH_ID = 1;

/** The requests of one UI client of `jig web`, which its event stream answers. */
export class Rpc {
  #pending = new Map<number, Pending>();
  #nextId = 10;
  /** The client ID that the event stream's hello names. */
  client = "";

  /** `report` shows the error of a request. */
  constructor(readonly report: (text: string) => void) {}

  readonly request: Request = (method, ...[params, done]) => {
    const id = this.#nextId++;
    const message = params === undefined ? { id, method } : { id, method, params };
    this.#pending.set(id, { method, done: done as Pending["done"] });
    fetch(`/rpc?token=${encodeURIComponent(token)}&client=${this.client}`, {
      method: "POST",
      body: JSON.stringify(message),
    }).then((response) => {
      if (!response.ok) this.settle({ id, error: { code: "unsent", message: `HTTP ${response.status}` } });
    }, () => this.settle({ id, error: { code: "unsent", message: "the proxy is not reachable" } }));
    return id;
  };

  /** Waits for the response to the attach request that the event stream sends. */
  expectAttach(done: Done<"attach">) {
    this.#pending.set(ATTACH_ID, { method: "attach", done: done as Pending["done"] });
  }

  settle(response: Response) {
    const entry = this.#pending.get(response.id);
    if (!entry) return;
    this.#pending.delete(response.id);
    const handled = entry.done?.(response.result, response.error);
    if (response.error && handled !== true) {
      this.report(`${entry.method}: ${response.error.code} ${response.error.message ?? ""}`.trim());
    }
  }

  /** Fails every pending request except `keep`, since the core will not answer them. */
  failPending(keep: number | null) {
    for (const id of [...this.#pending.keys()]) {
      if (id !== keep) this.settle({ id, error: { code: "detached", message: "reconnected" } });
    }
  }

  clear() {
    this.#pending.clear();
  }
}
