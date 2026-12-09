import { SvelteMap } from "svelte/reactivity";
import { Feed } from "./feed.svelte.ts";
import { rootId } from "./ids.ts";
import { type AgentRun, idleRun } from "./live.ts";
import type { Pane } from "./pane.svelte.ts";
import type { Agent, Attached, Dialog, Job, Level, RestartPending, Session, SessionChoice } from "./protocol.ts";
import type { Notification, Request } from "./rpc.ts";
import { expandProject, listSessions, sessionProject, sidebar } from "./sidebar/store.svelte.ts";
import { app, readOptions } from "./state.svelte.ts";
import { accepts, REPLAY_PAGE } from "./transcript/model.svelte.ts";

/** The panes that show a connection's agents, and the focused one among them. */
export interface PaneHost {
  panes(): Pane[];
  focused(): Pane | undefined;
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
  jobs = $state(new SvelteMap<string, Job>());
  dialogs = $state<Dialog[]>([]);
  /** The run state of each agent that is running or that ended a run, by agent ID. */
  runs = $state(new SvelteMap<string, AgentRun>());
  /** Replaces the status line, for states of the connection. */
  line = $state<{ text: string; kind: string } | null>({ text: "connecting", kind: "" });
  restartPending = $state<RestartPending>({ state: "none", reason: "" });
  /** The feeds by agent ID, one for each agent that a pane shows. */
  readonly feeds = new SvelteMap<string, Feed>();
  /** Whether the core attached, so that subscriptions go to it. */
  #live = false;
  #counts = new Map<string, number>();
  #selection = { model: "", level: null as Level | null };

  constructor(readonly request: Request, readonly host: PaneHost) {}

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
    feed = new Feed(key, (cursor, failed) =>
      this.request("replay", { agent: key, before: cursor, limit: REPLAY_PAGE }, (_, error) => error && failed()));
    feed.selection = this.#selectionOf(key);
    feed.running = this.runs.get(key)?.started_ms != null;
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
    if (this.#live) this.request("unsubscribe", key);
  }

  #subscribe(feed: Feed) {
    if (this.agents.has(feed.agent)) {
      this.request("subscribe", feed.agent);
    }
    this.request("replay", { agent: feed.agent, limit: REPLAY_PAGE });
  }

  /** The agent's run, and the activity of its oldest open dialog. */
  run(agent: string): AgentRun {
    const key = rootId(agent);
    const waiting = this.dialogs.find((dialog) => rootId(dialog.agent) === key)?.activity ?? null;
    const run = this.runs.get(key) ?? idleRun;
    return waiting === run.waiting ? run : { ...run, waiting };
  }

  #updateRun(agent: string, change: Partial<AgentRun>) {
    const key = rootId(agent);
    const run = { ...(this.runs.get(key) ?? idleRun), ...change };
    this.runs.set(key, run);
    const feed = this.feeds.get(key);
    if (feed && feed.running !== (run.started_ms != null)) feed.setRunning(run.started_ms != null);
  }

  hasRunningJobs(agent: string): boolean {
    const target = rootId(agent);
    for (const job of this.jobs.values()) {
      if (!job.status && rootId(job.agent) === target) return true;
    }
    return false;
  }

  /** Marks the connection dead when the core ends. */
  disconnect() {
    this.#live = false;
    this.dialogs = [];
    this.runs.clear();
    for (const feed of this.feeds.values()) feed.setRunning(false);
  }

  /** Starts again before the core attaches, as on a new event stream. */
  reset() {
    this.#live = false;
    this.restartPending = { state: "none", reason: "" };
    this.dialogs = [];
    for (const feed of this.feeds.values()) feed.clear();
  }

  /** Takes the core's attach result. The event stream subscribes to the root agent itself. */
  attached(result: Attached) {
    const { options, invalid } = readOptions(result.options);
    if (!app.optionsLoaded) {
      app.options = options;
      app.optionsLoaded = true;
    }
    this.line = null;
    this.session = result.session;
    this.connecting = result.session.id;
    const states = result.agents.map(({ started_ms, ended, activity, retry, ...agent }) => ({
      agent,
      state: { started_ms, ended, activity, retry },
    }));
    this.agents = new SvelteMap(states.map(({ agent }) => [rootId(agent.id), agent]));
    this.models = result.session.models;
    this.#selection = { model: result.session.model, level: result.session.level };
    for (const feed of this.feeds.values()) feed.selection = this.#selectionOf(feed.agent);
    this.jobs = new SvelteMap(result.jobs.map((job) => [job.id, { ...job }]));
    this.runs.clear();
    for (const { agent, state } of states) {
      this.#updateRun(agent.id, {
        started_ms: state.started_ms,
        activity: state.activity,
        retry: state.retry,
        failure: state.ended?.reason === "failed" ? firstLine(state.ended.error ?? "") || "failed" : null,
      });
    }
    for (const feed of this.feeds.values()) {
      const running = this.runs.get(feed.agent)?.started_ms != null;
      if (feed.running !== running) feed.setRunning(running);
    }
    const main = this.feeds.get(result.session.id);
    if (main) main.usage = result.usage;
    for (const dialog of result.dialogs) this.#openDialog(dialog);
    for (const text of invalid) this.note("err", text);
    listSessions().then(() => {
      const current = sidebar.list.find((entry) => entry.id === result.session.id);
      if (current) expandProject(sessionProject(current));
    });
    this.#live = true;
    const root = result.session.id;
    for (const feed of this.feeds.values()) {
      if (feed.agent !== root) this.#subscribe(feed);
    }
    if (!this.feeds.has(root)) this.request("unsubscribe", root);
  }

  /** Shows a line in the focused pane on this session, or in another pane on it. */
  note(level: string, text: string) {
    const feed = this.#fallback();
    if (feed) feed.transcript.note(level, text);
    else console.warn(text);
  }

  #fallback() {
    const pane = this.host.focused() ?? this.host.panes()[0];
    return pane ? this.feed(pane.agent) : this.feeds.get(this.root);
  }

  handle(message: Notification) {
    if (message.method === "tool_progress") {
      for (const job of this.jobs.values()) {
        if (!job.status && job.call === message.params.call_id) {
          this.jobs.set(job.id, { ...job, progress: message.params.text, display: message.params.display });
        }
      }
    }
    if (message.method === "notice" && (message.params.agents.length > 0 || !message.agent)) {
      const listed = message.params.agents;
      const feeds = listed.length > 0 ? listed.map((id) => this.feed(id)) : [...this.feeds.values()];
      for (const feed of new Set(feeds)) feed?.transcript.handle(message);
      return;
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
      case "resync":
        for (const feed of this.feeds.values()) feed.clear();
        this.jobs.clear();
        this.runs.clear();
        break;
      case "running":
        this.#updateRun(message.params.agent, {
          started_ms: message.params.time,
          activity: null,
          retry: null,
          failure: null,
        });
        this.line = null;
        break;
      case "idle":
        this.#updateRun(message.params.agent, {
          started_ms: null,
          activity: null,
          retry: null,
          failure: message.params.reason === "failed" ? firstLine(message.params.error ?? "") || "failed" : null,
        });
        if (!message.params.agent.includes("/")) listSessions();
        break;
      case "activity": {
        const { text, progress } = message.params;
        this.#updateRun(message.params.agent, { activity: text ? { text, progress } : null });
        break;
      }
      case "retry": this.#updateRun(message.params.agent, { retry: message.params.retry }); break;
      case "session":
        if (this.session) this.session = { ...this.session, ...message.params };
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
      case "dialog_open": this.#openDialog(message.params); break;
      case "dialog_close": this.dialogs = this.dialogs.filter((dialog) => dialog.id !== message.params); break;
      case "ui_options": {
        const { options, invalid } = readOptions(message.params);
        app.options = options;
        app.optionsLoaded = true;
        for (const text of invalid) this.note("err", text);
        break;
      }
      case "restart_pending": this.restartPending = message.params; break;
      case "agent_start":
      case "agent_update": {
        const key = rootId(message.params.id);
        this.agents.set(key, message.params);
        const feed = this.feeds.get(key);
        if (feed) feed.selection = this.#selectionOf(key);
        if (!message.params.parent) listSessions();
        break;
      }
      case "job_start": this.jobs.set(message.params.id, { ...message.params }); break;
      case "job_end": {
        const job = this.jobs.get(message.params.id);
        if (job) this.jobs.set(job.id, { ...job, ...message.params, progress: "", display: { text: "", runs: [] } });
        break;
      }
      case "job_remove": this.jobs.delete(message.params); break;
      case "vars": break;
      case "run_action": break;
      default: console.warn("unknown message", message);
    }
  }

  /** Handles a message of the agent that `feed` shows. Returns false for a message of the session. */
  #handleFeed(feed: Feed, message: Notification): boolean {
    if (accepts(message)) {
      if (message.method === "replay_start" && !message.params.prepend) feed.queued = [];
      feed.transcript.handle(message);
      return true;
    }
    switch (message.method) {
      case "queued_prompt": feed.queued.push(message.params); break;
      case "prompt_start": {
        const index = feed.queued.findIndex((prompt) => prompt.id === message.params.id);
        if (index < 0) break;
        const [prompt] = feed.queued.splice(index, 1);
        feed.transcript.prompt(prompt.text, message.params.time, prompt.from, prompt.images);
        break;
      }
      case "prompts_returned":
        feed.queued.splice(0, message.params.count);
        if (message.params.text || (message.params.images && message.params.images.length > 0)) {
          this.#returnPrompts(feed.agent, message.params.text, message.params.images ?? []);
        }
        break;
      case "usage": feed.usage = message.params; break;
      case "actions": feed.available = new SvelteMap(message.params.map((action) => [action.name, action])); break;
      default: return false;
    }
    return true;
  }

  // Returned prompts go back to the focused pane's prompt box when it shows the agent.
  #returnPrompts(agent: string, text: string, images: import("./protocol.ts").Image[] = []) {
    const focused = this.host.focused();
    const pane = focused?.agent === agent ? focused : this.host.panes().find((pane) => pane.agent === agent);
    if (pane) pane.restore(text, images);
  }

  #openDialog(dialog: Dialog) {
    if (!this.dialogs.some((open) => open.id === dialog.id)) this.dialogs.push(dialog);
  }
}

function firstLine(text: string): string {
  const end = text.indexOf("\n");
  return end < 0 ? text : text.slice(0, end);
}
