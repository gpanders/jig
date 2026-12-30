import { SvelteMap } from "svelte/reactivity";
import { Conversions } from "./conversions.svelte.ts";
import { Feed, type Queued } from "./feed.svelte.ts";
import { rootId } from "./ids.ts";
import { type AgentTurn, idleTurn } from "./live.ts";
import type { Pane } from "./pane.svelte.ts";
import { Folds, Tabs } from "./parts.svelte.ts";
import type {
  Agent,
  AgentSnapshot,
  Attached,
  AttachmentProvider,
  Dialog,
  Job,
  Level,
  RestartPending,
  Session,
  SessionChoice,
  Surface,
  SurfaceView,
} from "$protocol";
import type { Notification, Request, RpcError } from "./rpc.ts";
import { isPageHidden, sendBrowserNotification } from "./notifications.ts";
import { push } from "./push.svelte.ts";
import { expandProject, listSessions, sessionProject, sidebar } from "./sidebar/store.svelte.ts";
import { readOptions } from "./options.ts";
import { app } from "./state.svelte.ts";
import { showToast } from "./toast.svelte.ts";
import { accepts, REPLAY_PAGE } from "./transcript/model.svelte.ts";

/** The panes that show a connection's agents, and the focused one among them. */
export interface PaneHost {
  panes(): Pane[];
  focused(): Pane | undefined;
  focusPane?(pane: Pane): void;
  onSurfaceUpdate?(surface: Surface): void;
  onSurfaceRemove?(id: string): void;
  onRunStarted?(agent: string): void;
  onRunCompleted?(agent: string): void;
  onAgentRemoved?(agent: string): void;
}

/**
 * The state of one session's core: the attach result, models, agent index,
 * jobs and dialogs, and a feed for each agent that a pane shows.
 */
export class Connection {
  session = $state<Session | null>(null);
  /** The session that the page attaches to before the core confirms it. */
  connecting = $state("");
  agents = $state(new SvelteMap<string, Agent>());
  models = $state<SessionChoice[]>([]);
  attachmentProviders = $state<AttachmentProvider[]>([]);
  jobs = $state(new SvelteMap<string, Job>());
  surfaces = $state(new SvelteMap<string, Surface>());
  readonly #folds = new Map<string, Folds>();
  readonly #tabs = new Map<string, Tabs>();
  readonly #surfaceViews = new Map<string, Map<number, SurfaceView>>();
  readonly #reportedViews = new Map<string, SurfaceView[]>();
  dialogs = $state<Dialog[]>([]);
  /** The turn state of each agent that is running or that ended a turn, by agent ID. */
  turns = $state(new SvelteMap<string, AgentTurn>());
  /** Replaces the status line, for states of the connection. */
  line = $state<{ text: string; kind: string } | null>({ text: "connecting", kind: "" });
  restartPending = $state<RestartPending>({ none: {} });
  /** The feeds by agent ID, one for each agent that a pane shows. */
  readonly feeds = new SvelteMap<string, Feed>();
  /** The converted forms of code blocks. */
  readonly conversions: Conversions;
  /** Whether the core attached, so that subscriptions go to it. */
  #live = false;
  #counts = new Map<string, number>();
  #subscribed = new Set<string>();
  #selection = { model: "", level: null as Level | null };

  constructor(readonly request: Request, readonly host: PaneHost) {
    this.conversions = new Conversions(request, () => this.#live);
  }

  /** Chat models selectable for an agent. */
  get chatModels(): SessionChoice[] {
    return this.models.filter((choice) => choice.kind !== "transcription");
  }

  /** Whether the core can transcribe voice prompts. */
  get canTranscribe(): boolean {
    return this.models.some((choice) => choice.kind === "transcription" && choice.default);
  }

  /** Whether the core is currently attached and accepting live requests. */
  get live() {
    return this.#live;
  }

  /** The ID of the session's root agent. */
  get root() {
    return this.session?.id ?? this.connecting;
  }

  feed(agent: string) {
    return this.feeds.get(rootId(agent));
  }

  /** The agent's title. */
  title(agent: string) {
    const info = this.agents.get(rootId(agent));
    if (!info) return "";
    return info.parent ? info.title || info.name : info.title;
  }

  /** The title or name of the agent that asks in a dialog, when the session has more than one agent. */
  asker(agent: string) {
    if (this.agents.size < 2) return "";
    const info = this.agents.get(rootId(agent));
    return info ? info.title || info.name : "";
  }

  #selectionOf(agent: string) {
    const info = this.agents.get(agent);
    return info ? { model: info.model, level: info.level } : { ...this.#selection };
  }

  /** Whether the agent can take a prompt now or after it loads. */
  known(agent: string) {
    const key = rootId(agent);
    return key === this.root || this.agents.has(key);
  }

  /** Subscribes to `agent` for one more pane, and returns its feed. */
  retain(agent: string): Feed {
    const key = rootId(agent);
    this.#counts.set(key, (this.#counts.get(key) ?? 0) + 1);
    let feed = this.feeds.get(key);
    if (feed) return feed;
    feed = new Feed(key, (range, failed) =>
      this.request("replay", { agent: key, ...range, limit: REPLAY_PAGE }, (_, error) => error && failed()));
    feed.selection = this.#selectionOf(key);
    feed.running = this.turns.get(key)?.started_ms != null;
    this.feeds.set(key, feed);
    if (this.#live) this.#subscribe(feed);
    return feed;
  }

  /** Lets go of `agent` for one pane, and unsubscribes when no pane shows it. */
  release(agent: string) {
    const key = rootId(agent);
    const count = (this.#counts.get(key) ?? 0) - 1;
    if (count > 0) {
      this.#counts.set(key, count);
      return;
    }
    this.#counts.delete(key);
    const feed = this.feeds.get(key);
    if (!feed) return;
    this.feeds.delete(key);
    feed.dispose();
    if (this.#live && this.#subscribed.delete(key)) this.request("unsubscribe", key);
  }

  #subscribe(feed: Feed) {
    feed.queued = [];
    if (this.agents.has(feed.agent)) {
      this.#subscribed.add(feed.agent);
      this.request("subscribe", { agent: feed.agent });
    }
    this.#replay(feed);
  }

  #replay(feed: Feed) {
    this.request("replay", { agent: feed.agent, limit: REPLAY_PAGE });
  }

  /** The agent's turn, and the activity of its oldest open dialog. */
  turn(agent: string): AgentTurn {
    const key = rootId(agent);
    const waiting =
      this.dialogs.find((dialog) => dialog.agent && rootId(dialog.agent) === key)?.activity ?? null;
    const turn = this.turns.get(key) ?? idleTurn;
    return waiting === turn.waiting ? turn : { ...turn, waiting };
  }

  /** Applies an agent's metadata and turn state. */
  #useAgent({ agent, state: { started_ms, ended, activity, retry } }: AgentSnapshot) {
    this.agents.set(rootId(agent.id), agent);
    this.#updateRun(agent.id, {
      started_ms,
      activity: activity?.text ? activity : null,
      retry,
      failure: ended?.reason === "failed" ? firstLine(ended.error ?? "") || "failed" : null,
    });
  }

  #updateRun(agent: string, change: Partial<AgentTurn>) {
    const key = rootId(agent);
    const turn = { ...(this.turns.get(key) ?? idleTurn), ...change };
    this.turns.set(key, turn);
    const feed = this.feeds.get(key);
    if (feed && feed.running !== (turn.started_ms != null)) feed.setRunning(turn.started_ms != null);
  }

  /** The running jobs of the agents in the tree of `root`. Empty for a child agent. */
  runningJobs(root: string): Job[] {
    return [...this.jobs.values()].filter((job) => !job.status && rootId(job.agent) === root);
  }

  hasRunningJobs(agent: string): boolean {
    return this.runningJobs(rootId(agent)).length > 0;
  }

  setAttachmentProviders(list: AttachmentProvider[]) {
    this.attachmentProviders = list;
    for (const pane of this.host.panes()) pane.syncProviders(list);
  }

  /** Marks the connection dead when the core ends. */
  disconnect() {
    this.#live = false;
    this.#subscribed.clear();
    this.dialogs = [];
    this.turns.clear();
    for (const pane of this.host.panes()) pane.dismissCompletion();
    for (const feed of this.feeds.values()) feed.setRunning(false);
  }

  /** Starts again before the core attaches, as on a new connection. */
  reset(preserve = false) {
    this.#live = false;
    this.#subscribed.clear();
    this.#reportedViews.clear();
    this.restartPending = { none: {} };
    this.dialogs = [];
    for (const pane of this.host.panes()) pane.dismissCompletion();
    if (!preserve) {
      this.surfaces.clear();
      this.#surfaceViews.clear();
      for (const feed of this.feeds.values()) feed.clear();
    }
  }

  /** Reports or clears `paneId`'s active viewport dimensions for `surfaceId`. */
  setSurfaceView(paneId: number, surfaceId: string, view: SurfaceView | null) {
    let byPane = this.#surfaceViews.get(surfaceId);
    if (view == null) {
      if (!byPane || !byPane.delete(paneId)) return;
      if (byPane.size === 0) this.#surfaceViews.delete(surfaceId);
    } else {
      if (!byPane) this.#surfaceViews.set(surfaceId, (byPane = new Map()));
      byPane.set(paneId, view);
    }
    this.#syncSurfaceViews(surfaceId);
  }

  #syncSurfaceViews(surfaceId: string) {
    if (!this.#live) return;
    const byPane = this.#surfaceViews.get(surfaceId);
    const views = byPane ? [...byPane.values()].slice(0, 32) : [];
    const prev = this.#reportedViews.get(surfaceId);
    if (views.length === 0) {
      if (!prev || prev.length === 0) return;
      this.#reportedViews.delete(surfaceId);
    } else {
      if (prev && sameSurfaceViews(prev, views)) return;
      this.#reportedViews.set(surfaceId, views);
    }
    this.request("surface_view", { surface: surfaceId, views }, () => true);
  }

  /** The folds of the parts of the surface `id`. */
  foldsOf(id: string): Folds {
    let folds = this.#folds.get(id);
    if (!folds) this.#folds.set(id, (folds = new Folds()));
    return folds;
  }

  /** Active tab selections of the parts of the surface `id`. */
  tabsOf(id: string): Tabs {
    let tabs = this.#tabs.get(id);
    if (!tabs) this.#tabs.set(id, (tabs = new Tabs()));
    return tabs;
  }

  /** Takes the core's attach result. `jig web` subscribes to the root agent itself. */
  attached(result: Attached) {
    const { given, invalid } = readOptions(result.options);
    const snapshot = result.snapshot;
    app.given = given;
    this.line = null;
    this.session = snapshot.session;
    this.connecting = snapshot.session.id;
    this.agents = new SvelteMap();
    this.models = snapshot.session.models;
    this.setAttachmentProviders(snapshot.attachment_providers ?? []);
    this.#selection = { model: snapshot.session.model, level: snapshot.session.level };
    this.jobs = new SvelteMap(snapshot.jobs.map((job) => [job.id, { ...job }]));
    this.surfaces = new SvelteMap((snapshot.surfaces ?? []).map((surface) => [surface.id, surface]));
    this.turns.clear();
    for (const agent of snapshot.agents) this.#useAgent(agent);
    for (const feed of this.feeds.values()) {
      feed.selection = this.#selectionOf(feed.agent);
      feed.vars = null;
      const running = this.turns.get(feed.agent)?.started_ms != null;
      if (feed.running !== running) feed.setRunning(running);
    }
    const main = this.feeds.get(snapshot.session.id);
    if (main) main.usage = snapshot.usage;
    for (const dialog of snapshot.dialogs) this.#openDialog(dialog);
    for (const text of invalid) this.note("err", text);
    listSessions().then(() => {
      const current = sidebar.list.find((entry) => entry.id === snapshot.session.id);
      if (current) expandProject(sessionProject(current, app.options.group_by));
    });
    this.#live = true;
    this.conversions.renew();
    this.#subscribed.clear();
    const root = snapshot.session.id;
    if (this.feeds.has(root)) this.#subscribed.add(root);
    for (const feed of this.feeds.values()) {
      if (feed.agent !== root) this.#subscribe(feed);
    }
    if (!this.feeds.has(root)) this.request("unsubscribe", root);
    this.#reportedViews.clear();
    for (const surfaceId of this.#surfaceViews.keys()) this.#syncSurfaceViews(surfaceId);
  }

  /** Shows a line in the focused pane on this session, or in another pane on it. */
  note(level: string, text: string) {
    const feed = this.#fallback();
    if (feed) feed.transcript.note(level, text);
    else console.warn(text);
  }

  /** Shows the error of a request. */
  fail(method: string, { code, message }: RpcError) {
    if (code === "busy") showToast("err", "The agent is busy; try again");
    else if (code === "refused") showToast("err", "Too many queued prompts; try again later");
    else this.note("err", `${method}: ${code} ${message ?? ""}`.trim());
  }

  #fallback() {
    const pane = this.host.focused() ?? this.host.panes()[0];
    return pane ? this.feed(pane.agent) : this.feeds.get(this.root);
  }

  handle(message: Notification) {
    if (message.method === "actions") this.conversions.listed(message.params);
    if (message.method === "tool_progress") {
      for (const job of this.jobs.values()) {
        if (!job.status && job.call_id === message.params.call_id) {
          this.jobs.set(job.id, { ...job, progress: message.params.text, display: message.params.display });
        }
      }
    }
    if (message.method === "notice") {
      if (message.params.alert) {
        const target = message.agent ?? message.params.agents[0] ?? this.root;
        sendBrowserNotification(
          "alert",
          message.params.alert.title ?? this.#titleFor(target),
          message.params.alert.body,
          { onClick: () => this.#focusAgent(target) },
        );
      }
      if (message.params.agents.length > 0 || !message.agent) {
        const listed = message.params.agents;
        const feeds = listed.length > 0 ? listed.map((id) => this.feed(id)) : [...this.feeds.values()];
        for (const feed of new Set(feeds)) feed?.transcript.handle(message);
        return;
      }
    }
    if (message.agent) {
      const feed = this.feed(message.agent);
      if (!feed || this.#handleFeed(feed, message)) return;
    } else if (accepts(message) || message.method === "prompts_returned") {
      const feed = this.#fallback();
      if (feed) this.#handleFeed(feed, message);
      return;
    }
    switch (message.method) {
      case "messages_dropped":
        this.jobs.clear();
        this.turns.clear();
        if (this.session) this.session = { ...this.session, vars: null };
        for (const feed of this.feeds.values()) {
          feed.vars = null;
          feed.queued = [];
        }
        this.#reportedViews.clear();
        for (const surfaceId of this.#surfaceViews.keys()) this.#syncSurfaceViews(surfaceId);
        for (const feed of this.feeds.values()) this.#replay(feed);
        break;
      case "session_updated":
        if (this.session) this.session = { ...this.session, cwd: message.params.cwd };
        listSessions();
        break;
      case "selection": {
        const feed = this.feed(message.params.agent);
        if (feed) feed.selection = { model: message.params.model, level: message.params.level };
        break;
      }
      case "models": this.models = message.params; break;
      case "usage": {
        const feed = this.feeds.get(this.root);
        if (feed) feed.usage = message.params;
        break;
      }
      case "dialog_opened": this.#openDialog(message.params); break;
      case "dialog_closed": this.dialogs = this.dialogs.filter((dialog) => dialog.id !== message.params); break;
      case "surface_updated": {
        this.surfaces.set(message.params.id, message.params);
        this.#folds.get(message.params.id)?.retain(message.params.parts);
        this.#tabs.get(message.params.id)?.retain(message.params.parts);
        this.host.onSurfaceUpdate?.(message.params);
        break;
      }
      case "surface_removed": {
        this.surfaces.delete(message.params);
        this.#folds.delete(message.params);
        this.#tabs.delete(message.params);
        this.#reportedViews.delete(message.params);
        this.host.onSurfaceRemove?.(message.params);
        break;
      }
      case "ui_options": {
        const { given, invalid } = readOptions(message.params);
        app.given = given;
        this.conversions.renew();
        for (const text of invalid) this.note("err", text);
        break;
      }
      case "restart_pending": this.restartPending = message.params; break;
      case "agent_started":
      case "agent_updated": {
        const { agent, state } = message.params;
        const key = rootId(agent.id);
        const known = this.agents.get(key);
        const wasRunning = this.turns.get(key)?.started_ms != null;
        this.#useAgent(message.params);
        const running = state.started_ms != null;
        if (running && !wasRunning) {
          this.line = null;
          this.host.onRunStarted?.(key);
        }
        if (wasRunning && !running) {
          const ended = state.ended;
          if (ended?.reason === "completed") this.host.onRunCompleted?.(key);
          if (!agent.parent && isPageHidden() && !push.on) {
            if (ended?.reason === "failed") {
              sendBrowserNotification(
                "failed",
                this.#titleFor(key),
                firstLine(ended.error || "Turn failed"),
                { tag: `turn:${this.root}`, onClick: () => this.#focusAgent(key) },
              );
            } else if (ended?.reason === "completed") {
              sendBrowserNotification(
                "finished",
                this.#titleFor(key),
                "Finished",
                { tag: `turn:${this.root}`, onClick: () => this.#focusAgent(key) },
              );
            }
          }
        }
        const changed = !known || known.title !== agent.title || (wasRunning && !running);
        if (!agent.parent && changed) listSessions();
        const feed = this.feeds.get(key);
        if (feed) feed.selection = this.#selectionOf(key);
        break;
      }
      case "agent_removed": {
        const key = rootId(message.params);
        this.agents.delete(key);
        this.turns.delete(key);
        for (const job of [...this.jobs.values()]) if (rootId(job.agent) === key) this.jobs.delete(job.id);
        this.host.onAgentRemoved?.(key);
        break;
      }
      case "job_started": this.jobs.set(message.params.id, { ...message.params }); break;
      case "job_ended": {
        const job = this.jobs.get(message.params.id);
        if (job) this.jobs.set(job.id, { ...job, ...message.params, progress: "", display: { text: "", runs: [] } });
        break;
      }
      case "job_removed": this.jobs.delete(message.params); break;
      case "vars":
        if (this.session) this.session = { ...this.session, vars: mergeVars(this.session.vars, message.params) };
        listSessions();
        break;
      case "attachment_providers": this.setAttachmentProviders(message.params); break;
      case "action_run": this.request("action_reply", { id: message.params.id, outcome: { error: "unknown action" } }); break;
      case "action_cancel": break;
      default: console.warn("unknown message", message);
    }
  }

  /** Handles a message of the agent that `feed` shows. Returns false for a message of the session. */
  #handleFeed(feed: Feed, message: Notification): boolean {
    if (message.method === "user_message" || message.method === "post") {
      this.#takeMessage(feed, message);
      return true;
    }
    if (accepts(message)) {
      feed.transcript.handle(message);
      return true;
    }
    switch (message.method) {
      case "prompts_returned":
        feed.queued = feed.queued.filter((entry) => !message.params.queue_refs.includes(entry.ref));
        if (message.params.text || message.params.attachments.length > 0) {
          this.#returnPrompts(feed.agent, message.params.text, message.params.attachments);
        }
        break;
      case "usage": feed.usage = message.params; break;
      case "agent_vars": feed.vars = mergeVars(feed.vars, message.params); break;
      case "actions": feed.available = new SvelteMap(message.params.map((action) => [action.name, action])); break;
      default: return false;
    }
    return true;
  }

  /**
   * Shows a prompt or a post in the queue or in the transcript. One without
   * text keeps the content of the queued message with its `queue_ref`.
   */
  #takeMessage(feed: Feed, message: Extract<Notification, { method: "user_message" | "post" }>) {
    const { queue_ref: ref, queued, id, time } = message.params;
    const known = ref == null ? undefined : feed.queued.find((entry) => entry.ref === ref);
    if (message.params.text == null && !known) {
      console.warn("a message without content arrived", message);
      if (!queued) feed.transcript.missing(id);
      return;
    }
    if (queued && ref != null) {
      if (message.params.text == null) return;
      const entry = { method: message.method, ref, params: message.params } as Queued;
      feed.queued = known ? feed.queued.map((old) => old === known ? entry : old) : [...feed.queued, entry];
      return;
    }
    if (known) feed.queued = feed.queued.filter((entry) => entry !== known);
    if (message.params.text != null || !known) return feed.transcript.handle(message);
    const params = { ...known.params, id, time, queued: false };
    feed.transcript.handle({ method: known.method, params, agent: feed.agent } as typeof message);
  }

  /** Effective published variables for `agent`, with agent variables taking precedence over session variables. */
  varsFor(agent: string): Record<string, unknown> {
    const sessionVars = asRecord(this.session?.vars);
    const agentVars = this.feed(agent)?.vars;
    if (!sessionVars && !agentVars) return {};
    return { ...sessionVars, ...agentVars };
  }

  // Returned prompts go back to the focused pane's prompt box when it shows the agent.
  #returnPrompts(agent: string, text: string, attachments: import("$protocol").PromptAttachment[] = []) {
    const focused = this.host.focused();
    const pane = focused && !focused.surface && focused.agent === agent
      ? focused
      : this.host.panes().find((pane) => !pane.surface && pane.agent === agent);
    if (pane) pane.restore(text, attachments);
  }

  #openDialog(dialog: Dialog) {
    if (this.dialogs.some((open) => open.id === dialog.id)) return;
    this.dialogs.push(dialog);
    if (!isPageHidden() || push.on) return;
    const target = dialog.agent || this.root;
    const body = dialog.activity || dialog.questions[0]?.text.text || "Waiting for your input";
    sendBrowserNotification("waiting", this.#titleFor(target), body, {
      tag: `dialog:${this.root}:${dialog.id}`,
      onClick: () => this.#focusAgent(target),
    });
  }

  #titleFor(agentId: string): string {
    const agent = this.agents.get(rootId(agentId));
    if (agent?.title) return agent.title;
    if (this.session?.cwd) {
      const slash = this.session.cwd.lastIndexOf("/");
      if (slash >= 0 && slash + 1 < this.session.cwd.length) return this.session.cwd.slice(slash + 1);
      return this.session.cwd;
    }
    return "Jig";
  }

  #focusAgent(agentId: string) {
    const key = rootId(agentId);
    const panes = this.host.panes();
    const target = panes.find((pane) => rootId(pane.agent) === key) ?? panes[0];
    if (target) this.host.focusPane?.(target);
  }
}

function firstLine(text: string): string {
  const end = text.indexOf("\n");
  return end < 0 ? text : text.slice(0, end);
}

function sameSurfaceViews(a: SurfaceView[], b: SurfaceView[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const lhs = a[i];
    const rhs = b[i];
    if (
      (lhs.cols ?? null) !== (rhs.cols ?? null) ||
      (lhs.rows ?? null) !== (rhs.rows ?? null) ||
      (lhs.width ?? null) !== (rhs.width ?? null) ||
      (lhs.height ?? null) !== (rhs.height ?? null)
    ) {
      return false;
    }
  }
  return true;
}

function asRecord(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : null;
}

function mergeVars(current: unknown, patch: unknown): Record<string, unknown> | null {
  const incoming = asRecord(patch);
  if (!incoming) return asRecord(current);
  const next: Record<string, unknown> = { ...asRecord(current) };
  for (const [key, value] of Object.entries(incoming)) {
    if (value === null) delete next[key];
    else next[key] = value;
  }
  return Object.keys(next).length > 0 ? next : null;
}
