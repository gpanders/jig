import { Connection } from "./connection.svelte.ts";
import type { PaneHost } from "./connection.svelte.ts";
import { rootId, sessionOf } from "./ids.ts";
import type { Attached, Requests } from "$protocol";
import { ATTACH_ID, Rpc } from "./rpc.ts";
import type { Notification, Response, RpcError } from "./rpc.ts";
import { followHistory, listShown, showInUrl, showList, startScreens } from "./screens.ts";
import { applyStatus, listSessions, markRead, markSeen, markUnread, setStatusStreamed, sidebar, unloadSessionApi } from "./sidebar/store.svelte.ts";
import { defaults } from "./options.ts";
import { app, small, token } from "./state.svelte.ts";
import { showToast } from "./toast.svelte.ts";
import { REPLAY_PAGE } from "./transcript/model.svelte.ts";
import { Workspace } from "./workspace.svelte.ts";

const ATTACH: Requests["attach"] = {
  version: 1,
  name: "web",
  options: defaults,
  accept: [
    "text/x-diff", "text/html", "image/svg+xml", "application/vnd.jig.segments+json",
    "application/vnd.jig.input+json", "text/vnd.mermaid",
    "text/*",
    "application/json", "application/javascript", "application/x-javascript", "application/ecmascript",
    "application/x-sh", "application/x-shellscript", "application/x-lua", "application/x-python",
    "application/x-ruby", "application/typescript", "application/yaml", "application/x-yaml",
    "application/toml", "application/xml", "application/sql", "image/*",
  ],
};

const streams = new Map<Connection, Stream>();
let reloading = false;

setStatusStreamed(() => [...streams.values()].some((stream) => stream.connected));

/** The page's tabs and panes, with one connection for each session that a pane shows. */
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
  onRunStarted(agent) {
    markRead(agent);
  },
  onRunCompleted(agent) {
    const isRoot = agent === sessionOf(agent);
    if (!isRoot && !workspace.hasOpenAgent(agent)) return;
    if (document.hidden || listShown() || !workspace.visibleAgents().has(agent)) markUnread(agent);
    else markSeen(agent);
  },
  onAgentRemoved(agent) {
    markRead(agent);
  },
}, matchMedia("(display-mode: standalone)").matches ? localStorage : null);

/** The connection of the focused pane. */
export function focusedConnection(): Connection | undefined {
  return workspace.focused?.connection;
}

/** Reports a problem in the focused pane, or in a toast while the session list covers it. */
export function report(text: string) {
  if (listShown()) showToast("err", text);
  else focusedConnection()?.note("err", text);
}

/** Shows a state of the focused pane's connection in place of its status line. */
export function setLine(text: string, kind = "") {
  const connection = focusedConnection();
  if (connection) connection.line = { text, kind };
}

let lastSingleView: {
  agent: string;
  paneId: number;
  prevAgent: string;
  at: number;
} | null = null;

/** Shows the agent `id` (focusing an existing tab/pane if already open), or the focused session's root agent for null. */
export function view(id: string | null) {
  const pane = workspace.focused;
  const target = id ?? pane?.connection.root ?? "";
  if (!target) return;
  if (workspace.focusAgent(target)) {
    lastSingleView = null;
    return;
  }
  if (!pane) return;
  if (!pane.surface && pane.agent && rootId(pane.agent) !== rootId(target)) {
    lastSingleView = { agent: rootId(target), paneId: pane.id, prevAgent: pane.agent, at: performance.now() };
  } else {
    lastSingleView = null;
  }
  workspace.show(pane, target);
}

/** Opens the agent `id` in a split beside the focused pane, as `view` picks it. */
export function split(id: string | null) {
  workspace.split("row", id ?? focusedConnection()?.root);
}

/** Opens the agent `id` in a new tab, as `view` picks it. */
export function newTab(id: string | null, { fromDoubleClick = false }: { fromDoubleClick?: boolean } = {}) {
  const target = id ?? focusedConnection()?.root ?? "";
  if (!target) return;
  let restore: { paneId: number; prevAgent: string } | null = null;
  if (
    fromDoubleClick
    && lastSingleView
    && lastSingleView.agent === rootId(target)
    && performance.now() - lastSingleView.at < 800
  ) {
    restore = { paneId: lastSingleView.paneId, prevAgent: lastSingleView.prevAgent };
  }
  lastSingleView = null;
  workspace.newTab(target);
  if (restore) {
    const prevPane = workspace.panes.get(restore.paneId);
    if (prevPane) workspace.show(prevPane, restore.prevAgent);
  }
}

/** The agent that the URL's fragment names, or "new". */
export function agentInHash() {
  try {
    return decodeURIComponent(location.hash.slice(1));
  } catch {
    return "";
  }
}

let openSeq = 0;
let lastSingleOpen: {
  id: string;
  paneId: number;
  prevAgent: string;
  at: number;
  applied: boolean;
} | null = null;

/**
 * Opens the session `id`, a new one for "new" (in `cwd` or the focused session's directory),
 * or the latest one for "", in the focused pane, a split beside it, or a new tab.
 */
export async function openSession(
  id: string,
  {
    cwd,
    inSplit = false,
    inTab = false,
    fromDoubleClick = false,
  }: { cwd?: string; inSplit?: boolean; inTab?: boolean; fromDoubleClick?: boolean } = {},
) {
  const targetPane = workspace.focused;
  const seq = ++openSeq;
  if (!inSplit && !inTab && id && id !== "new" && workspace.focusSession(id)) {
    lastSingleOpen = null;
    leaveList(id);
    return;
  }
  let restore: { paneId: number; prevAgent: string } | null = null;
  if (inTab && fromDoubleClick) {
    if (
      lastSingleOpen
      && lastSingleOpen.id === id
      && lastSingleOpen.applied
      && lastSingleOpen.prevAgent
      && performance.now() - lastSingleOpen.at < 800
    ) {
      restore = { paneId: lastSingleOpen.paneId, prevAgent: lastSingleOpen.prevAgent };
    }
    lastSingleOpen = null;
  } else if (!inSplit && !inTab && id && id !== "new" && targetPane && !targetPane.surface) {
    lastSingleOpen = {
      id,
      paneId: targetPane.id,
      prevAgent: targetPane.agent,
      at: performance.now(),
      applied: false,
    };
  } else {
    lastSingleOpen = null;
  }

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
    report(`cannot open session: ${reason}`);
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
  if (!inSplit && !inTab && seq !== openSeq) return;
  const pane = targetPane && workspace.panes.has(targetPane.id) ? targetPane : workspace.focused;
  if (inTab) {
    workspace.newTab(opened);
    if (restore) {
      const prevPane = workspace.panes.get(restore.paneId);
      if (prevPane) workspace.show(prevPane, restore.prevAgent);
    }
  } else if (inSplit) {
    workspace.split("row", opened, pane?.id);
  } else if (pane) {
    workspace.show(pane, opened);
    if (lastSingleOpen && lastSingleOpen.id === id && lastSingleOpen.paneId === pane.id) {
      lastSingleOpen.applied = true;
    }
  }
  if (id) leaveList(opened);
}

// Goes from the phone's session list to the main agent of the session `id`.
function leaveList(id: string) {
  if (!listShown()) return;
  view(id);
  showList(false);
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
      history.replaceState(history.state, "", `${location.pathname}${location.search}`);
      showSidebar(true);
      setLine("Select a session");
    }
  }
  const err = await unloadSessionApi(id);
  if (err) {
    report(`cannot unload session: ${err}`);
    return false;
  }
  return true;
}

export function showSidebar(on: boolean) {
  if (small.current) {
    showList(on);
    return;
  }
  sidebar.open = on;
  app.look.sidebar = on;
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

async function reloadProxy() {
  const response = await fetch(`/reload?token=${encodeURIComponent(token)}`, { method: "POST" }).catch(() => null);
  if (response && !response.ok) {
    showToast("err", (await response.text()).trim());
    return;
  }
  waitForReload();
}

/** Restarts `connection`'s core and reloads the page, at the next safe point unless `force` holds. */
export function reloadAll(
  force = !("none" in (focusedConnection()?.restartPending ?? { none: {} })),
  connection: Connection | undefined = focusedConnection(),
) {
  if (!connection?.session || !connection.live) {
    reloadProxy();
    return;
  }
  connection.request("restart", { mode: force ? "force" : "auto" }, (result, error) => {
    if (error && error.code !== "detached") return;
    if (result && ("cancelled" in result || "reloaded" in result)) {
      connection.restartPending = { none: {} };
      if ("reloaded" in result) showToast("info", "Reloaded configuration and extensions");
      return;
    }
    if (result && "pending" in result) {
      const reason = result.pending || "safe point";
      connection.restartPending = force ? { forcing: reason } : { waiting: reason };
      return;
    }
    connection.restartPending = { none: {} };
    reloadProxy();
  });
}

/** Cancels a latched restart on `connection`'s core. */
export function cancelReload(connection: Connection | undefined = focusedConnection()) {
  if (!connection?.session || !connection.live || !("waiting" in connection.restartPending)) return;
  connection.request("restart", { mode: "cancel" }, (result, error) => {
    if (error) return;
    if (result && "cancelled" in result) connection.restartPending = { none: {} };
  });
}

type ServerEvent = { event: "status"; data: Parameters<typeof applyStatus>[0] } | { event: "reload" } | { event: "end" };

const RETRY_MS = 500;
const RETRY_MAX_MS = 5000;
/** The first close code of a connection that `jig web` refused. */
const REFUSED = 4400;

/** One UI client of `jig web`: the WebSocket to one session's core. */
class Stream {
  readonly rpc: Rpc;
  readonly connection: Connection;
  #socket: WebSocket | null = null;
  #retry = 0;
  #retryMs = RETRY_MS;
  #opening = false;
  #closed = false;
  /** Whether the core has answered on any connection. */
  #opened = false;
  /** Whether the connection failed and no request to replace it is in progress. */
  #lost = false;

  constructor(readonly id: string, host: PaneHost) {
    this.rpc = new Rpc((text) => this.#send(text), (method, error) => this.connection.fail(method, error));
    this.connection = new Connection(this.rpc.request, host);
    this.connection.connecting = id;
    if (id) this.#connect();
  }

  get connected() {
    return this.#socket?.readyState === WebSocket.OPEN;
  }

  close() {
    this.#closed = true;
    this.#drop();
    this.rpc.clear();
  }

  /** Connects again if the connection failed. Keeps the transcript. */
  resume() {
    if (!this.#lost || this.#closed || reloading) return;
    this.#opening = false;
    this.connection.line = { text: "Reconnecting", kind: "" };
    this.#connect();
  }

  #send(text: string) {
    if (!this.connected) return false;
    this.#socket?.send(text);
    return true;
  }

  #drop() {
    clearTimeout(this.#retry);
    const socket = this.#socket;
    this.#socket = null;
    if (!socket) return;
    socket.onmessage = null;
    socket.onclose = null;
    socket.close();
  }

  #connect() {
    this.#drop();
    this.#lost = false;
    const { connection, rpc, id } = this;
    const params = new URLSearchParams({ token, session: id, attach: JSON.stringify(ATTACH), limit: String(REPLAY_PAGE) });
    rpc.clear();
    connection.reset(this.#opened);
    rpc.expectAttach((result, error) => {
      if (result) connection.attached(result);
      else if (error?.code === "incompatible") {
        rpc.failPending(null);
        this.close();
        connection.disconnect();
        connection.line = { text: "The core uses a different protocol version than this UI. Restart jig.", kind: "" };
        return true;
      }
    });
    const url = new URL(`/connect?${params}`, location.href);
    url.protocol = url.protocol.replace("http", "ws");
    const socket = new WebSocket(url);
    this.#socket = socket;
    socket.onmessage = ({ data }) => {
      this.#opened = true;
      this.#opening = false;
      this.#retryMs = RETRY_MS;
      this.#receive(JSON.parse(data));
    };
    socket.onclose = ({ code }) => this.#ended(code);
  }

  #receive(message: Notification | Response | ServerEvent) {
    const { connection, rpc } = this;
    if ("event" in message) {
      if (message.event === "status") applyStatus(message.data);
      else if (message.event === "reload") waitForReload();
      else {
        this.#drop();
        rpc.failPending(null);
        connection.disconnect();
        connection.line = { text: "The core ended", kind: "" };
      }
    } else if (!("method" in message)) rpc.settle(message);
    else if (message.method !== "restarting") connection.handle(message);
    else {
      connection.restartPending = { none: {} };
      reloadProxy();
    }
  }

  #ended(code: number) {
    if (reloading) return;
    this.rpc.failPending(ATTACH_ID);
    if (code >= REFUSED) {
      this.#open();
      return;
    }
    this.#lost = true;
    this.connection.line = { text: "Reconnecting", kind: "" };
    this.#retry = window.setTimeout(() => this.resume(), this.#retryMs);
    this.#retryMs = Math.min(this.#retryMs * 2, RETRY_MAX_MS);
  }

  // The session has no live core, so `/open` starts one, once.
  async #open() {
    if (this.#opening) {
      this.#lost = true;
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
    this.#lost = true;
    this.connection.line = { text: "Cannot connect to the session", kind: "" };
    if (this.#opened) return;
    const reason = response ? (await response.text()).trim() : "the proxy is not reachable";
    this.connection.note("err", `cannot open session: ${reason}`);
    if (workspace.connections.size === 1) openSession("");
  }
}

/** Names the focused pane's agent in the URL's fragment. */
export function showInHash(agent: string) {
  showInUrl(agent, agentInHash());
}

export function start() {
  const resume = () => {
    if (document.hidden) return;
    for (const stream of streams.values()) stream.resume();
  };
  document.addEventListener("visibilitychange", resume);
  addEventListener("online", resume);
  addEventListener("hashchange", () => {
    const id = agentInHash();
    if (id === "new") openSession("new");
    else if (id) view(id);
  });
  followHistory();
  const initial = agentInHash();
  const restored = workspace.start(initial === "new" ? "" : initial);
  if (small.current) startScreens(restored || Boolean(initial));
  if (initial === "new" || (!initial && !restored)) openSession(initial);
}
