import type { ErrorCode, Notifications, Requests, Results } from "$protocol";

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

/** The ID of the attach request that `jig web` sends for a new connection. */
export const ATTACH_ID = 1;

/** The requests of one UI client of `jig web`. */
export class Rpc {
  #pending = new Map<number, Pending>();
  #nextId = 10;

  /** `send` returns false when there is no connection. `report` shows the error of a request. */
  constructor(
    readonly send: (text: string) => boolean,
    readonly report: (method: string, error: RpcError) => void,
  ) {}

  readonly request: Request = (method, ...[params, done]) => {
    const id = this.#nextId++;
    const message = params === undefined ? { id, method } : { id, method, params };
    this.#pending.set(id, { method, done: done as Pending["done"] });
    if (!this.send(JSON.stringify(message))) {
      queueMicrotask(() => this.settle({ id, error: { code: "unsent", message: "the core is not connected" } }));
    }
    return id;
  };

  /** Waits for the response to the attach request that `jig web` sends. */
  expectAttach(done: Done<"attach">) {
    this.#pending.set(ATTACH_ID, { method: "attach", done: done as Pending["done"] });
  }

  settle(response: Response) {
    const entry = this.#pending.get(response.id);
    if (!entry) return;
    this.#pending.delete(response.id);
    const handled = entry.done?.(response.result, response.error);
    if (response.error && handled !== true) {
      this.report(entry.method, response.error);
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
