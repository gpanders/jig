import { Connection } from "./connection.svelte.ts";
import type { Attached, Requests } from "./protocol.ts";
import { ATTACH_ID, clearPending, expectAttach, failPending, onRequestError, request, setClient, settle } from "./rpc.ts";
import type { Notification, Response } from "./rpc.ts";
import { listSessions, narrow, sessionOf, sidebar } from "./sidebar/store.svelte.ts";
import { app, defaults, token } from "./state.svelte.ts";
import { REPLAY_PAGE } from "./transcript/model.svelte.ts";
import { Workspace } from "./workspace.svelte.ts";

const ATTACH: Requests["attach"] = {
  version: 1,
  name: "web",
  options: defaults,
  accept: [
    "application/vnd.jig.code+json", "text/x-diff", "application/vnd.jig.segments+json", "text/*",
    "application/json", "application/javascript", "application/x-javascript", "application/ecmascript",
    "application/x-sh", "application/x-shellscript", "application/x-lua", "application/x-python",
    "application/x-ruby", "application/typescript", "application/yaml", "application/x-yaml",
    "application/toml", "application/xml", "application/sql", "image/*",
  ],
};

/** The page's tabs and panes. */
export const workspace = new Workspace();

/** The core of the session that the page shows. */
export const connection = new Connection(request, {
  panes: () => workspace.panes.values(),
  focused: () => workspace.focused ?? undefined,
});

let events: EventSource | null = null;
let reloading = false;

onRequestError((text) => connection.note("err", text));

export function setLine(text: string, kind = "") {
  connection.line = { text, kind };
}

/** Shows the agent `id` in the focused pane, or the root agent for null or an agent of another session. */
export function view(id: string | null) {
  workspace.focused?.show(ownAgent(id));
}

/** Opens the agent `id` in a split beside the focused pane, as `view` picks it. */
export function split(id: string | null) {
  workspace.split("row", ownAgent(id));
}

function ownAgent(id: string | null) {
  return id && sessionOf(id) === connection.root ? id : connection.root;
}

function applyAttach(result: Attached | undefined) {
  if (result) connection.attached(result);
}

/** The agent that the URL's fragment names, or "new". */
export function agentInHash() {
  try {
    return decodeURIComponent(location.hash.slice(1));
  } catch {
    return "";
  }
}

/** Opens the session `id`, a new one for "new" (in `cwd` or the active session's directory), or the latest one for "". */
export async function openSession(id: string, cwd?: string) {
  const targetCwd = id === "new" ? (cwd ?? connection.session?.cwd ?? "") : "";
  const body: Record<string, string> = {};
  if (id) body.session = id;
  if (targetCwd) body.cwd = targetCwd;
  const response = await fetch(`/open?token=${encodeURIComponent(token)}`, {
    method: "POST",
    body: JSON.stringify(body),
  }).catch(() => null);
  if (!response?.ok) {
    const reason = response ? (await response.text()).trim() : "the proxy is not reachable";
    connection.note("err", `cannot open session: ${reason}`);
    if (!events && id) openSession("");
    else if (!events) setLine("Cannot reach the core");
    return;
  }
  const opened: string | null = (await response.json()).session;
  if (!opened) {
    showSidebar(true);
    setLine("Select a session");
    return;
  }
  history.replaceState(null, "", `${location.pathname}${location.search}#${encodeURIComponent(opened)}`);
  connect(opened);
}

export function showSidebar(on: boolean) {
  sidebar.open = on;
  if (!narrow.matches) app.look.sidebar = on;
  if (on) listSessions();
}

async function waitForReload() {
  if (reloading) return;
  reloading = true;
  events?.close();
  events = null;
  setLine("Reloading…", "working");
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
  setLine("Reload timed out");
}

function reloadProxy() {
  fetch(`/reload?token=${encodeURIComponent(token)}`, { method: "POST" }).catch(() => null);
  waitForReload();
}

/** Restarts the core and reloads the page, at the next safe point unless `force` holds. */
export function reloadAll(force = Boolean(connection.restartPending)) {
  if (!connection.session || !events) {
    reloadProxy();
    return;
  }
  request("restart", { force }, (result, error) => {
    if (error && error.code !== "detached") return;
    if (result?.pending) {
      connection.restartPending = result.reason || "safe point";
      return;
    }
    connection.restartPending = "";
    reloadProxy();
  });
}

export function connect(id: string, fallbackToOpen = false) {
  events?.close();
  clearPending();
  connection.open(id);
  let opened = false;
  const params = new URLSearchParams({ token, session: id, attach: JSON.stringify(ATTACH), limit: String(REPLAY_PAGE) });
  expectAttach(applyAttach);
  const source = new EventSource(`/events?${params}`);
  events = source;
  source.addEventListener("hello", (event) => {
    const reconnected = opened;
    opened = true;
    setClient(JSON.parse(event.data).client);
    failPending(reconnected ? null : ATTACH_ID);
    connection.open(id);
    if (reconnected) expectAttach(applyAttach);
  });
  source.addEventListener("reload", () => waitForReload());
  source.addEventListener("end", () => {
    source.close();
    for (const feed of connection.feeds.values()) feed.setStatus({ run: null, activity: null, blocked: null, retry: null, failure: null });
    setLine("The core ended");
  });
  source.onmessage = (event) => {
    const message: Notification | Response = JSON.parse(event.data);
    if ("method" in message) {
      if (message.method === "restarting") {
        connection.restartPending = "";
        reloadProxy();
      } else connection.handle(message);
    } else {
      settle(message);
    }
  };
  source.onerror = () => {
    if (reloading) return;
    if (!opened && fallbackToOpen && source.readyState === EventSource.CLOSED) {
      source.close();
      if (events === source) events = null;
      openSession("");
      return;
    }
    setLine(source.readyState === EventSource.CLOSED ? "Cannot connect to the session" : "Reconnecting");
  };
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
    if (!id) return;
    const session = sessionOf(id);
    if (session !== connection.session?.id) {
      if (session !== connection.connecting) openSession(session);
    } else view(id);
  });
  const initial = agentInHash();
  workspace.start(connection, initial === "new" ? "" : initial);
  if (initial && initial !== "new") connect(sessionOf(initial), true);
  else openSession(initial);
}
