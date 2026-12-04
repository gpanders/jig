import { SvelteMap } from "svelte/reactivity";
import { clearDialogs, closeDialog, onReply, openDialog } from "./dialog/store.svelte.ts";
import type { Attached, Requests, Status } from "./protocol.ts";
import { ATTACH_ID, clearPending, expectAttach, failPending, onRequestError, request, setClient, settle } from "./rpc.ts";
import type { Notification, Response } from "./rpc.ts";
import { expandProject, listSessions, narrow, rootId, sessionProject, sidebar } from "./sidebar/store.svelte.ts";
import { app, defaults, isViewed, readOptions, token, viewed, viewedAgent } from "./state.svelte.ts";
import * as transcript from "./transcript/model.svelte.ts";

// Display records requested per replay page.
const REPLAY_PAGE = 120;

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

let events: EventSource | null = null;
let reloading = false;

onRequestError((text) => transcript.note("err", text));
onReply((id, answer) => request("dialog_reply", { id, answer }));

export function setLine(text: string, kind = "") {
  app.line = { text, kind };
}

function clearView() {
  transcript.clear();
  app.queued = [];
}

function clearJobs() {
  app.jobs.clear();
}

function handle(message: Notification) {
  if (message.method === "tool_progress") {
    for (const job of app.jobs.values()) {
      if (!job.status && job.call === message.params.call_id) {
        app.jobs.set(job.id, { ...job, progress: message.params.text, display: message.params.display });
      }
    }
  }
  if (transcript.accepts(message)) {
    if (message.method === "replay_start" && !message.params.prepend) app.queued = [];
    transcript.handle(message);
    return;
  }
  switch (message.method) {
    case "resync": clearView(); clearJobs(); break;
    case "subscription_end":
      if (app.viewing && message.params === app.viewing) refreshView();
      else if (!app.viewing && rootId(message.params) === app.session?.id) {
        clearView();
        subscribe();
      }
      break;
    case "queued_prompt": app.queued.push(message.params); break;
    case "prompt_start":
      app.queued.shift();
      transcript.prompt(message.params.text, message.params.time);
      break;
    case "prompts_returned":
      app.queued.splice(0, message.params.count);
      if (message.params.text) app.prompt = message.params.text + (app.prompt ? `\n\n${app.prompt}` : "");
      break;
    case "session":
      if (app.session) app.session = { ...app.session, ...message.params };
      listSessions();
      break;
    case "selection":
      if (!isViewed(message.params.agent)) break;
      app.selection = { model: message.params.model, level: message.params.level };
      break;
    case "models": app.models = message.params; break;
    case "usage": app.usage = message.params; break;
    case "actions": app.available = new SvelteMap(message.params.map((action) => [action.name, action])); break;
    case "status": setStatus(message.params); break;
    case "dialog_open": openDialog(message.params); break;
    case "dialog_close": closeDialog(message.params); break;
    case "restart_pending": app.restartPending = message.params || ""; break;
    case "restarting":
      app.restartPending = "";
      reloadProxy();
      break;
    case "run_action": break;
    case "agent_start":
    case "agent_update":
      app.agents.set(message.params.id, message.params);
      if (!message.params.parent) {
        app.sessionTitle = message.params.title ?? "";
        listSessions();
      }
      refreshView();
      break;
    case "agent_end": {
      const agent = app.agents.get(message.params);
      if (agent && message.params === app.viewing) app.viewingTitle = agent.title || agent.name;
      app.agents.delete(message.params);
      refreshView();
      break;
    }
    case "job_start":
      app.jobs.set(message.params.id, { ...message.params });
      break;
    case "job_end": {
      const job = app.jobs.get(message.params.id);
      if (!job) break;
      app.jobs.set(job.id, { ...job, ...message.params, progress: "", display: { text: "", runs: [] } });
      break;
    }
    case "job_remove": app.jobs.delete(message.params); break;
    case "job_output": transcript.appendOutput(message.params.call, message.params.text); break;
    case "vars": break;
    default: console.warn("unknown message", message);
  }
}

function setStatus(status: Status) {
  if (!status.run) transcript.endRun();
  if (!status.run && app.running) listSessions();
  app.status = status;
  app.running = Boolean(status.run);
  app.line = null;
}

function subscribe() {
  const id = viewed();
  if (!app.viewing || viewedAgent()) request("subscribe", id);
  request("replay", { agent: id, limit: REPLAY_PAGE });
}

/** Shows the agent `id`, or the main agent for null or an agent of another session. */
export function view(id: string | null) {
  const next = id && rootId(id) !== app.session?.id ? id : null;
  if (next === app.viewing) return;
  request("unsubscribe", viewed());
  app.viewing = next;
  app.viewingTitle = "";
  clearView();
  subscribe();
  refreshView();
}

function refreshView() {
  sidebar.current = app.session?.id ?? "";
  sidebar.viewing = app.viewing;
  sidebar.agents = [...app.agents.values()];
}

function applyAttach(result: Attached | undefined) {
  if (!result) return;
  const { options, invalid } = readOptions(result.options);
  for (const text of invalid) transcript.note("err", text);
  app.options = options;
  app.session = result.session;
  app.connecting = result.session.id;
  app.agents = new SvelteMap(result.agents.map((agent) => [agent.id, agent]));
  if (app.viewing && !app.agents.has(app.viewing)) app.viewing = null;
  app.sessionTitle = result.agents.find((agent) => !agent.parent)?.title ?? "";
  app.models = result.session.models;
  app.selection = { model: result.session.model, level: result.session.level };
  app.jobs = new SvelteMap(result.jobs.map((job) => [job.id, { ...job }]));
  app.usage = result.usage;
  for (const dialog of result.dialogs) openDialog(dialog);
  refreshView();
  listSessions().then(() => {
    const cur = sidebar.list.find((entry) => entry.id === result.session.id);
    if (cur) expandProject(sessionProject(cur));
  });
  if (app.viewing) {
    request("unsubscribe", result.session.id);
    subscribe();
  }
}

export function sessionInHash() {
  try {
    return decodeURIComponent(location.hash.slice(1));
  } catch {
    return "";
  }
}

/** Opens the session `id`, a new one for "new" (in `cwd` or the active session's directory), or the latest one for "". */
export async function openSession(id: string, cwd?: string) {
  const targetCwd = id === "new" ? (cwd ?? app.session?.cwd ?? "") : "";
  const body: Record<string, string> = {};
  if (id) body.session = id;
  if (targetCwd) body.cwd = targetCwd;
  const response = await fetch(`/open?token=${encodeURIComponent(token)}`, {
    method: "POST",
    body: JSON.stringify(body),
  }).catch(() => null);
  if (!response?.ok) {
    const reason = response ? (await response.text()).trim() : "the proxy is not reachable";
    transcript.note("err", `cannot open session: ${reason}`);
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
export function reloadAll(force = Boolean(app.restartPending)) {
  if (!app.session || !events) {
    reloadProxy();
    return;
  }
  request("restart", { force }, (result, error) => {
    if (error && error.code !== "detached") return;
    if (result?.pending) {
      app.restartPending = result.reason || "safe point";
      return;
    }
    app.restartPending = "";
    reloadProxy();
  });
}

export function connect(id: string, fallbackToOpen = false) {
  events?.close();
  clearPending();
  app.restartPending = "";
  if (id !== app.session?.id) {
    app.session = null;
    app.sessionTitle = "";
    app.viewing = null;
    app.viewingTitle = "";
    app.agents = new SvelteMap();
    app.jobs = new SvelteMap();
    app.status = null;
    app.running = false;
    app.usage = null;
    clearDialogs();
    refreshView();
  }
  app.connecting = id;
  let opened = false;
  const params = new URLSearchParams({ token, session: id, attach: JSON.stringify(ATTACH), limit: String(REPLAY_PAGE) });
  clearView();
  expectAttach(applyAttach);
  const source = new EventSource(`/events?${params}`);
  events = source;
  source.addEventListener("hello", (event) => {
    const reconnected = opened;
    opened = true;
    setClient(JSON.parse(event.data).client);
    app.restartPending = "";
    failPending(reconnected ? null : ATTACH_ID);
    clearDialogs();
    if (reconnected) {
      clearView();
      expectAttach(applyAttach);
    }
  });
  source.addEventListener("reload", () => waitForReload());
  source.addEventListener("end", () => {
    source.close();
    setStatus({ run: null, activity: null, blocked: null, retry: null, failure: null });
    setLine("The core ended");
  });
  source.onmessage = (event) => {
    const message: Notification | Response = JSON.parse(event.data);
    if ("method" in message) {
      if (message.agent && !isViewed(message.agent)) return;
      handle(message);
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

export function start() {
  addEventListener("hashchange", () => {
    const id = sessionInHash();
    if (id && id !== app.session?.id && id !== app.connecting) openSession(id);
  });
  const initial = sessionInHash();
  if (initial && initial !== "new") connect(initial, true);
  else openSession(initial);
}
