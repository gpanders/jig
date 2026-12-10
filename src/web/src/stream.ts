import { Connection } from "./connection.svelte.ts";
import type { PaneHost } from "./connection.svelte.ts";
import { sessionOf } from "./ids.ts";
import type { Attached, Requests } from "./protocol.ts";
import { ATTACH_ID, Rpc } from "./rpc.ts";
import type { Notification, Response, RpcError } from "./rpc.ts";
import { listSessions, narrow, sidebar, unloadSessionApi } from "./sidebar/store.svelte.ts";
import { app, defaults, token } from "./state.svelte.ts";
import { REPLAY_PAGE } from "./transcript/model.svelte.ts";
import { Workspace } from "./workspace.svelte.ts";

const ATTACH: Requests["attach"] = {
  version: 1,
  name: "web",
  options: defaults,
  accept: [
    "application/vnd.jig.code+json", "text/x-diff", "application/vnd.jig.segments+json", "text/html", "image/svg+xml",
    "text/*",
    "application/json", "application/javascript", "application/x-javascript", "application/ecmascript",
    "application/x-sh", "application/x-shellscript", "application/x-lua", "application/x-python",
    "application/x-ruby", "application/typescript", "application/yaml", "application/x-yaml",
    "application/toml", "application/xml", "application/sql", "image/*",
  ],
};

const streams = new Map<Connection, Stream>();
let reloading = false;

/** The page's tabs and panes, with one event stream for each session that a pane shows. */
export const workspace = new Workspace({
  open(id, host) {
    const stream = new Stream(id, host);
    streams.set(stream.connection, stream);
    return stream.connection;
  },
  close(connection) {
    streams.get(connection)?.close();
    streams.delete(connection);
  },
});

/** The connection of the focused pane. */
export function focusedConnection(): Connection | undefined {
  return workspace.focused?.connection;
}

/** Shows a state of the focused pane's connection in place of its status line. */
export function setLine(text: string, kind = "") {
  const connection = focusedConnection();
  if (connection) connection.line = { text, kind };
}

/** Shows the agent `id` in the focused pane, or the focused session's root agent for null. */
export function view(id: string | null) {
  const pane = workspace.focused;
  if (pane) workspace.show(pane, id ?? pane.connection.root);
}

/** Opens the agent `id` in a split beside the focused pane, as `view` picks it. */
export function split(id: string | null) {
  workspace.split("row", id ?? focusedConnection()?.root);
}

/** The agent that the URL's fragment names, or "new". */
export function agentInHash() {
  try {
    return decodeURIComponent(location.hash.slice(1));
  } catch {
    return "";
  }
}

/**
 * Opens the session `id`, a new one for "new" (in `cwd` or the focused session's directory),
 * or the latest one for "", in the focused pane or in a split beside it.
 */
export async function openSession(id: string, { cwd, inSplit = false }: { cwd?: string; inSplit?: boolean } = {}) {
  const targetPane = workspace.focused;
  const targetCwd = id === "new" ? (cwd ?? targetPane?.connection.session?.cwd ?? "") : "";
  const body: Record<string, string> = {};
  if (id) body.session = id;
  if (targetCwd) body.cwd = targetCwd;
  const response = await fetch(`/open?token=${encodeURIComponent(token)}`, {
    method: "POST",
    body: JSON.stringify(body),
  }).catch(() => null);
  if (!response?.ok) {
    const reason = response ? (await response.text()).trim() : "the proxy is not reachable";
    focusedConnection()?.note("err", `cannot open session: ${reason}`);
    const shown = [...workspace.connections.values()].some((connection) => connection.session);
    if (!shown && id) openSession("");
    else if (!shown) setLine("Cannot reach the core");
    return;
  }
  const opened: string | null = (await response.json()).session;
  if (!opened) {
    showSidebar(true);
    setLine("Select a session");
    return;
  }
  const pane = targetPane && workspace.panes.has(targetPane.id) ? targetPane : workspace.focused;
  if (inSplit) workspace.split("row", opened, pane?.id);
  else if (pane) workspace.show(pane, opened);
}

export async function unloadSession(id: string): Promise<boolean> {
  if (!id) return false;
  const affected = [...workspace.panes.values()].filter((pane) => sessionOf(pane.agent) === id);
  for (const pane of affected) {
    if (!workspace.panes.has(pane.id)) continue;
    if (workspace.panes.size > 1) {
      workspace.close(pane.id);
    } else {
      workspace.show(pane, "");
      history.replaceState(null, "", `${location.pathname}${location.search}`);
      showSidebar(true);
      setLine("Select a session");
    }
  }
  const err = await unloadSessionApi(id);
  if (err) {
    focusedConnection()?.note("err", `cannot unload session: ${err}`);
    return false;
  }
  return true;
}

export function showSidebar(on: boolean) {
  sidebar.open = on;
  if (!narrow.matches) app.look.sidebar = on;
  if (on) listSessions();
}

function setAllLines(text: string, kind = "") {
  for (const connection of workspace.connections.values()) connection.line = { text, kind };
}

async function waitForReload() {
  if (reloading) return;
  reloading = true;
  for (const stream of streams.values()) stream.close();
  setAllLines("Reloading…", "working");
  const deadline = Date.now() + 10000;
  while (Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 150));
    const response = await fetch(`/status?token=${encodeURIComponent(token)}`).catch(() => null);
    if (response?.ok) {
      location.reload();
      return;
    }
  }
  reloading = false;
  setAllLines("Reload timed out");
}

function reloadProxy() {
  fetch(`/reload?token=${encodeURIComponent(token)}`, { method: "POST" }).catch(() => null);
  waitForReload();
}

/** Restarts `connection`'s core and reloads the page, at the next safe point unless `force` holds. */
export function reloadAll(
  force = focusedConnection()?.restartPending.state !== "none",
  connection: Connection | undefined = focusedConnection(),
) {
  if (!connection?.session || !connection.live) {
    reloadProxy();
    return;
  }
  connection.request("restart", { mode: force ? "force" : "auto" }, (result, error) => {
    if (error && error.code !== "detached") return;
    if (result?.outcome === "cancelled" || result?.outcome === "reloaded") {
      connection.restartPending = { state: "none", reason: "" };
      if (result.outcome === "reloaded") connection.note("info", "Reloaded configuration and extensions.");
      return;
    }
    if (result?.outcome === "pending") {
      connection.restartPending = {
        state: force ? "forcing" : "waiting",
        reason: result.reason || "safe point",
      };
      return;
    }
    connection.restartPending = { state: "none", reason: "" };
    reloadProxy();
  });
}

/** Cancels a latched restart on `connection`'s core. */
export function cancelReload(connection: Connection | undefined = focusedConnection()) {
  if (!connection?.session || !connection.live || connection.restartPending.state !== "waiting") return;
  connection.request("restart", { mode: "cancel" }, (result, error) => {
    if (error) return;
    if (result?.outcome === "cancelled") connection.restartPending = { state: "none", reason: "" };
  });
}

/** One UI client of `jig web`: the event stream and the requests of one session's core. */
class Stream {
  readonly rpc: Rpc;
  readonly connection: Connection;
  #source: EventSource | null = null;
  #opening = false;
  #closed = false;

  constructor(readonly id: string, host: PaneHost) {
    this.rpc = new Rpc((text) => this.connection.note("err", text));
    this.connection = new Connection(this.rpc.request, host);
    this.connection.connecting = id;
    if (id) this.#connect();
  }

  close() {
    this.#closed = true;
    this.#source?.close();
    this.#source = null;
    this.rpc.clear();
  }

  #connect() {
    const { connection, rpc, id } = this;
    const applyAttach = (result: Attached | undefined, error?: RpcError) => {
      if (result) connection.attached(result);
      else if (error?.code === "incompatible") {
        rpc.failPending(null);
        this.close();
        connection.disconnect();
        connection.line = { text: "The core uses a different protocol version than this UI. Restart jig.", kind: "" };
        return true;
      }
    };
    let opened = false;
    const params = new URLSearchParams({ token, session: id, attach: JSON.stringify(ATTACH), limit: String(REPLAY_PAGE) });
    rpc.clear();
    connection.reset();
    rpc.expectAttach(applyAttach);
    const source = new EventSource(`/events?${params}`);
    this.#source = source;
    source.addEventListener("hello", (event) => {
      const reconnected = opened;
      opened = true;
      rpc.client = JSON.parse(event.data).client;
      rpc.failPending(reconnected ? null : ATTACH_ID);
      connection.reset();
      if (reconnected) rpc.expectAttach(applyAttach);
    });
    source.addEventListener("reload", () => waitForReload());
    source.addEventListener("end", () => {
      source.close();
      rpc.failPending(null);
      connection.disconnect();
      connection.line = { text: "The core ended", kind: "" };
    });
    source.onmessage = (event) => {
      const message: Notification | Response = JSON.parse(event.data);
      if (!("method" in message)) rpc.settle(message);
      else if (message.method !== "restarting") connection.handle(message);
      else {
        connection.restartPending = { state: "none", reason: "" };
        reloadProxy();
      }
    };
    source.onerror = () => {
      if (reloading || this.#closed) return;
      if (!opened && source.readyState === EventSource.CLOSED) {
        source.close();
        this.#open();
        return;
      }
      connection.line = { text: source.readyState === EventSource.CLOSED ? "Cannot connect to the session" : "Reconnecting", kind: "" };
    };
  }

  // The session has no live core, so `/open` starts one, once.
  async #open() {
    if (this.#opening) {
      this.connection.line = { text: "Cannot connect to the session", kind: "" };
      return;
    }
    this.#opening = true;
    const response = await fetch(`/open?token=${encodeURIComponent(token)}`, {
      method: "POST",
      body: JSON.stringify({ session: this.id }),
    }).catch(() => null);
    if (this.#closed) return;
    if (response?.ok) {
      this.#connect();
      return;
    }
    const reason = response ? (await response.text()).trim() : "the proxy is not reachable";
    this.connection.note("err", `cannot open session: ${reason}`);
    this.connection.line = { text: "Cannot connect to the session", kind: "" };
    if (workspace.connections.size === 1) openSession("");
  }
}

/** Names the focused pane's agent in the URL's fragment. */
export function showInHash(agent: string) {
  if (agent && agent !== agentInHash()) {
    history.replaceState(null, "", `${location.pathname}${location.search}#${encodeURIComponent(agent)}`);
  }
}

export function start() {
  addEventListener("hashchange", () => {
    const id = agentInHash();
    if (id === "new") openSession("new");
    else if (id) view(id);
  });
  const initial = agentInHash();
  const restored = workspace.start(initial === "new" ? "" : initial);
  if (initial === "new" || (!initial && !restored)) openSession(initial);
}
