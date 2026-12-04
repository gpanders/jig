import type { Notifications, Requests, Results } from "./protocol.ts";
import { token } from "./state.svelte.ts";

export interface RpcError {
  code: string;
  message?: string;
}

export type Response = { id: number; result?: unknown; error?: RpcError };

/** A notification from the core, for the agent named by `agent` when set. */
export type Notification = {
  [M in keyof Notifications]: { method: M; params: Notifications[M]; agent?: string };
}[keyof Notifications];

type Done<M extends keyof Requests> = (result: Results[M] | undefined, error?: RpcError) => void;

interface Pending {
  method: string;
  done?: (result: unknown, error?: RpcError) => void;
}

/** The ID of the attach request that opening the event stream sends. */
export const ATTACH_ID = 1;

const pending = new Map<number, Pending>();
let nextId = 10;
let client = "";
let report: (text: string) => void = () => {};

/** Sets where the errors of requests show. */
export function onRequestError(handler: (text: string) => void) {
  report = handler;
}

export function setClient(id: string) {
  client = id;
}

export function request<M extends keyof Requests>(
  method: M,
  ...[params, done]: Requests[M] extends null ? [params?: undefined, done?: Done<M>] : [params: Requests[M], done?: Done<M>]
): number {
  const id = nextId++;
  const message = params === undefined ? { id, method } : { id, method, params };
  pending.set(id, { method, done: done as Pending["done"] });
  fetch(`/rpc?token=${encodeURIComponent(token)}&client=${client}`, {
    method: "POST",
    body: JSON.stringify(message),
  }).then((response) => {
    if (!response.ok) settle({ id, error: { code: "unsent", message: `HTTP ${response.status}` } });
  }, () => settle({ id, error: { code: "unsent", message: "the proxy is not reachable" } }));
  return id;
}

/** Waits for the response to the attach request that the event stream sends. */
export function expectAttach(done: Done<"attach">) {
  pending.set(ATTACH_ID, { method: "attach", done: done as Pending["done"] });
}

export function settle(response: Response) {
  const entry = pending.get(response.id);
  if (!entry) return;
  pending.delete(response.id);
  if (response.error) {
    report(`${entry.method}: ${response.error.code} ${response.error.message ?? ""}`.trim());
  }
  entry.done?.(response.result, response.error);
}

/** Fails every pending request except `keep`, since the core will not answer them. */
export function failPending(keep: number | null) {
  for (const id of [...pending.keys()]) {
    if (id !== keep) settle({ id, error: { code: "detached", message: "reconnected" } });
  }
}

export function clearPending() {
  pending.clear();
}
