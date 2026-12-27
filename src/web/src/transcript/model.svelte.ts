import { tick, untrack } from "svelte";
import type { Available, Block, Bundle, Compaction, Image, Job, Notifications, Part, ReplayPage } from "$protocol";
import { Folds, Tabs } from "../parts.svelte.ts";
import type { Notification } from "../rpc.ts";
import { app } from "../state.svelte.ts";
import { formatElapsed } from "../time.svelte.ts";
import { Fade } from "./fade.ts";
import { Flow } from "./flow.ts";

const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");

type Call = Notifications["tool_call"];

export class User {
  readonly kind = "user";
  open = $state(false);
  /** `from` is the id of the agent that sent the text, or empty for the user. */
  constructor(readonly text: string, readonly time: number, readonly from = "", readonly images: Image[] = []) {}
}

export class Divider {
  readonly kind = "divider";
  constructor(readonly text: string) {}
}

export function bundlePlainText(bundle: Bundle): string {
  if (typeof bundle["text/plain"] === "string") return bundle["text/plain"];
  const segments = bundle["application/vnd.jig.segments+json"] as Block | undefined;
  if (segments && typeof segments.text === "string") return segments.text;
  if (typeof bundle["text/markdown"] === "string") return bundle["text/markdown"];
  for (const [mime, value] of Object.entries(bundle)) {
    if (!mime.startsWith("image/") && typeof value === "string") return value;
  }
  return "";
}

function collectPartsText(parts: Part[], out: string[], depth: number) {
  if (depth >= 16) return;
  for (const { title, bundle = {}, parts: children } of parts) {
    if (title?.text) out.push(title.text);
    const diff = bundle["text/x-diff"];
    const text = (typeof diff === "string" ? diff : bundlePlainText(bundle)).replace(/\n+$/, "");
    if (text) out.push(text);
    if (children?.length) collectPartsText(children, out, depth + 1);
  }
}

/** The text that `parts` show, with each part's title above it and without trailing newlines. */
export function partsText(parts: Part[]): string {
  const out: string[] = [];
  collectPartsText(parts, out, 0);
  return out.join("\n");
}

/** The text of a call's input, without the notes that follow a typed part such as a command. */
export function inputSource(parts: Part[]): string {
  const typed = parts.filter(({ bundle = {} }) => !("application/vnd.jig.segments+json" in bundle));
  return partsText(typed.length > 0 ? typed : parts);
}

export class Notice {
  readonly kind = "notice";
  constructor(readonly level: string, readonly content: Bundle) {}

  get text(): string {
    return bundlePlainText(this.content);
  }
}

export class Post {
  readonly kind = "post";
  open = $state(false);
  constructor(readonly label: string, readonly text: string) {}
}

export class Display {
  readonly kind = "display";
  open = $state(true);
  readonly folds = new Folds();
  readonly tabs = new Tabs();
  constructor(readonly parts: Part[], readonly time: number) {}
}

export class Text {
  text = $state("");
  open = $state(app.options.thinking === "expanded");
  /** The whole text, ahead of `text` while it streams. */
  raw = "";
  readonly #flow = new Flow();
  readonly #fade = new Fade();
  #flowing = false;
  /** Whether no more text arrives. */
  ended = $state(false);
  constructor(readonly kind: "assistant" | "thinking", readonly time: number) {}

  /** Whether `text` shows the whole text and no more arrives. */
  get complete(): boolean {
    return this.ended && this.text.length === this.raw.length;
  }

  sync() {
    this.#flowing = false;
    this.text = this.raw;
  }

  /** Fades in the words that `advance` added. Call it when `root` shows a new `text`. */
  readonly fadeIn = (root: HTMLElement) => {
    if (reducedMotion.matches) return;
    this.#fade.apply(root, this.#flowing);
  };

  append(text: string) {
    this.raw += text;
    this.#flow.arrive(this.raw.length - this.text.length);
  }

  /** Shows the text due after `elapsed` ms, and returns whether that is all of it. */
  advance(elapsed: number) {
    if (reducedMotion.matches) this.sync();
    else {
      this.#flowing = true;
      this.text = this.raw.slice(0, this.#flow.next(this.raw, this.text.length, elapsed));
    }
    return this.text.length === this.raw.length;
  }
}

/** How long a running call shows nothing, in milliseconds. */
export const SHOW_DELAY_MS = 200;
/** How long a call that showed as running keeps that look at least. */
export const MIN_RUNNING_MS = 400;

/**
 * How a call's look differs from its state: `hidden` shows nothing, and
 * `running` keeps the running look after the call ended.
 */
export type Held = "none" | "hidden" | "running";

/**
 * How a call that was seen at `seen` and ended at `done` shows at `now`, and
 * when that changes next unless the call ends first. A call that ends within
 * the show delay never looks as if it runs.
 */
export function presentation(seen: number, done: number | null, now: number, grouped = false): { held: Held; next: number | null } {
  const shown = seen + SHOW_DELAY_MS;
  if (done === null) return now < shown ? { held: "hidden", next: shown } : { held: "none", next: null };
  if (done < shown || grouped) return { held: "none", next: null };
  const until = Math.max(done, shown + MIN_RUNNING_MS);
  return now < until ? { held: "running", next: until } : { held: "none", next: null };
}

export class Tool {
  readonly kind = "tool";
  call = $state.raw<Call>(undefined!);
  streaming = $state(false);
  state = $state<"pending" | "running" | "done" | "failed">("pending");
  open = $state(app.options.tools === "expanded");
  /** Whether the open call shows its whole input instead of a scroll region. */
  inputFull = $state(false);
  /** Whether the open call shows its whole output instead of a scroll region. */
  outputFull = $state(false);
  time = $state(0);
  startedMs = $state<number | null>(null);
  elapsedMs = $state<number | null>(null);
  summary = $state.raw<Block | null>(null);
  progress = $state("");
  progressDisplay = $state.raw<Block | null>(null);
  body = $state.raw<Part[]>([]);
  output = $state("");
  raw = "";
  readonly inputFolds = new Folds();
  readonly outputFolds = new Folds();
  readonly inputTabs = new Tabs();
  readonly outputTabs = new Tabs();
  actions = $state.raw<Available[]>([]);
  children = $state<Tool[]>([]);
  group: Group | null = null;
  groupOpen = $state(false);
  held = $state<Held>("none");
  readonly live: boolean;
  readonly seenAt: number;
  doneAt: number | null = null;
  timer: ReturnType<typeof setTimeout> | undefined;
  constructor(call: Call, live = true) {
    this.call = call;
    this.live = live;
    this.streaming = Boolean(call.streaming);
    this.seenAt = live ? performance.now() : 0;
    if (live) this.present();
  }

  sync() {
    this.output = this.raw;
  }

  advance() {
    this.sync();
    return true;
  }

  dispose() {
    clearTimeout(this.timer);
    this.timer = undefined;
  }

  /** Updates `held` for the current time, and again when it changes next. */
  present() {
    if (!this.live) return;
    const now = performance.now();
    if ((this.state === "done" || this.state === "failed") && this.doneAt === null) this.doneAt = now;
    const shown = presentation(this.seenAt, this.doneAt, now, app.options.tools === "coalesced");
    this.held = shown.held;
    clearTimeout(this.timer);
    this.timer = undefined;
    if (shown.next !== null) this.timer = setTimeout(() => this.present(), shown.next - now);
  }
}

/** The root's calls between two replies, which show as one row. */
export class Group {
  readonly kind = "group";
  calls = $state<Tool[]>([]);
  current = $state(true);
}

export type Item = User | Divider | Notice | Post | Display | Text | Tool | Group;

// The messages that build the transcript. A replay keeps them and builds the
// newest first, so a long session shows without building all of it.
const METHODS = new Set<string>([
  "user_message", "reply_started", "reply", "thinking_delta", "text_delta", "stream_discarded",
  "tool_call", "tool_started", "tool_output", "tool_progress", "tool_result", "notice", "post", "display", "compaction",
]);

type Built = Extract<Notification, {
  method:
    | "user_message" | "reply_started" | "reply" | "thinking_delta" | "text_delta" | "stream_discarded"
    | "tool_call" | "tool_started" | "tool_output" | "tool_progress" | "tool_result" | "notice" | "post" | "display" | "compaction";
}>;

export type TranscriptMessage = Built | Extract<Notification, { method: "replay_started" | "replay_ended" }>;

// Display records requested per replay page.
export const REPLAY_PAGE = 120;
// How many messages the end of a replay builds at once.
const REPLAY_TAIL = 200;

interface Chunk {
  messages: Built[];
  /** The latest time before the chunk, for the dividers between prompts. */
  latest: number;
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();

// The least time between two updates, so that a page shows about 15 a second.
const UPDATE_MS = 60;

const dirty = new Set<Text | Tool>();
let timer: ReturnType<typeof setTimeout> | undefined;
let frame = 0;
let updated = 0;

function schedule(item: Text | Tool) {
  dirty.add(item);
  if (timer !== undefined || frame !== 0) return;
  updated = Math.max(updated, performance.now() - UPDATE_MS);
  wait();
}

function wait() {
  timer = setTimeout(() => {
    timer = undefined;
    frame = requestAnimationFrame(update);
  }, Math.max(0, updated + UPDATE_MS - performance.now()));
}

function update() {
  frame = 0;
  const now = performance.now();
  const elapsed = now - updated;
  updated = now;
  for (const item of dirty) if (item.advance(elapsed)) dirty.delete(item);
  if (dirty.size > 0) wait();
}

function flush() {
  clearTimeout(timer);
  timer = undefined;
  cancelAnimationFrame(frame);
  frame = 0;
  for (const item of dirty) item.sync();
  dirty.clear();
}

class Builder {
  #open: Text | null = null;
  held: Item[] = [];
  run: { calls: Tool[]; group: Group | null } | null = null;
  replyTime = 0;

  constructor(
    readonly owner: Transcript,
    public items: Item[],
    public latest: number,
    public streaming: boolean,
    public tools = owner.tools,
  ) {}

  /** The text that the next delta extends. */
  get open(): Text | null {
    return this.#open;
  }

  set open(text: Text | null) {
    if (this.#open && this.#open !== text) this.#open.ended = true;
    this.#open = text;
  }

  settle() {
    if (this.run?.group) this.run.group.current = false;
    this.run = null;
  }

  handle(message: Built) {
    switch (message.method) {
      case "reply_started":
        this.#startReply(message.params.time);
        break;
      case "reply":
        this.#startReply(message.params.time);
        if (message.params.thinking.trim()) this.delta("thinking", message.params.thinking);
        if (message.params.text.trim()) this.delta("assistant", message.params.text);
        this.open = null;
        break;
      case "user_message": {
        const { text, time, images } = message.params;
        this.user(text ?? "", time ?? 0, "", images);
        break;
      }
      case "text_delta": this.delta("assistant", message.params); break;
      case "thinking_delta": this.delta("thinking", message.params); break;
      case "stream_discarded":
        this.discardCalls(message.params.calls ?? []);
        this.discard("assistant", message.params.text);
        this.discard("thinking", message.params.thinking);
        this.open = null;
        this.release();
        break;
      case "tool_call": this.call(message.params); break;
      case "tool_started": this.start(message.params); break;
      case "tool_output": this.output(message.params.call_id, message.params.text); break;
      case "tool_progress": this.progress(message.params); break;
      case "tool_result": this.result(message.params); break;
      case "notice":
        if (Object.keys(message.params.content).length > 0) {
          this.aside(new Notice(message.params.kind, message.params.content));
        }
        break;
      case "post": this.post(message.params); break;
      case "display":
        this.seen(message.params.time);
        this.aside(new Display(message.params.parts, message.params.time));
        break;
      case "compaction":
        this.aside(new Divider(formatCompaction(message.params)));
        break;
    }
  }

  #startReply(time: number) {
    this.open = null;
    this.release();
    this.replyTime = time;
    this.seen(time);
  }

  seen(time: number) {
    if (time > 0) this.latest = Math.max(this.latest, time);
  }

  release() {
    for (const item of this.held.splice(0)) this.items.push(item);
  }

  // A notice that arrives while a reply streams waits below it.
  aside(item: Item) {
    this.settle();
    if (this.streaming && this.owner.host.running() && this.open) {
      this.held.push(item);
      return;
    }
    this.open = null;
    this.items.push(item);
  }

  post(post: Notifications["post"]) {
    const { name, origin, from_agent: from } = post;
    const text = post.text ?? "";
    const time = post.time ?? 0;
    if (origin === "agent" && !name && from) {
      if (this.streaming && this.owner.host.running() && this.open) {
        this.seen(time);
        this.aside(new User(text, time, from));
        return;
      }
      return this.user(text, time, from);
    }
    this.seen(time);
    this.aside(new Post(name || origin, text));
  }

  user(text: string, time: number, from = "", images: Image[] = []) {
    this.open = null;
    this.release();
    this.settle();
    const divider = app.options.divider;
    if (divider > 0 && this.latest > 0 && time - this.latest > divider * 1000) {
      const newDay = new Date(this.latest).toDateString() !== new Date(time).toDateString();
      this.items.push(new Divider(clock(time, newDay)));
    }
    this.seen(time);
    this.items.push(new User(text, time, from, images));
  }

  delta(kind: Text["kind"], text: string) {
    if (this.open?.kind !== kind && !text.trim()) return;
    if (kind === "assistant" || app.options.thinking !== "hidden") this.settle();
    if (this.open?.kind !== kind) {
      this.release();
      this.open = new Text(kind, kind === "assistant" ? this.replyTime : 0);
      this.items.push(this.open);
    }
    this.open.append(text);
    if (this.streaming) schedule(this.open);
    else this.open.sync();
  }

  discard(kind: Text["kind"], count: number) {
    if (count <= 0) return;
    const index = this.items.findLastIndex((item): item is Text => item.kind === kind);
    if (index < 0) return;
    const item = this.items[index] as Text;
    const bytes = encoder.encode(item.raw);
    item.raw = decoder.decode(bytes.subarray(0, Math.max(0, bytes.length - count)));
    if (!item.raw.trim()) {
      this.items.splice(index, 1);
      if (this.open === item) this.open = null;
      return;
    }
    item.sync();
  }

  discardCalls(ids: string[]) {
    for (const id of ids) {
      const tool = this.tools.get(id);
      if (!tool) continue;
      tool.dispose();
      this.tools.delete(id);
      if (tool.call.parent) {
        const parent = this.tools.get(tool.call.parent);
        if (parent) {
          const at = parent.children.indexOf(tool);
          if (at >= 0) parent.children.splice(at, 1);
        }
        continue;
      }
      if (this.run) {
        const at = this.run.calls.indexOf(tool);
        if (at >= 0) this.run.calls.splice(at, 1);
      }
      if (tool.group) {
        const group = tool.group;
        const at = group.calls.indexOf(tool);
        if (at >= 0) group.calls.splice(at, 1);
        tool.group = null;
        const groupIndex = this.items.indexOf(group);
        if (group.calls.length === 1) {
          const remaining = group.calls[0];
          remaining.group = null;
          if (groupIndex >= 0) this.items[groupIndex] = remaining;
          if (this.run?.group === group) this.run.group = null;
        } else if (group.calls.length === 0) {
          if (groupIndex >= 0) this.items.splice(groupIndex, 1);
          if (this.run?.group === group) this.settle();
        }
      } else {
        const at = this.items.indexOf(tool);
        if (at >= 0) this.items.splice(at, 1);
        if (this.run && this.run.calls.length === 0) this.settle();
      }
    }
  }

  call(call: Call) {
    const existing = this.tools.get(call.call_id);
    if (existing && (existing.state === "pending" || existing.state === "running")) {
      existing.call = call;
      existing.inputFolds.retain(call.body);
      existing.streaming = Boolean(call.streaming);
      if (!existing.streaming) {
        existing.progress = "";
        existing.progressDisplay = null;
      }
      return;
    }
    existing?.dispose();
    const tool = new Tool(call, this.streaming);
    this.tools.set(call.call_id, tool);
    const parent = call.parent ? this.tools.get(call.parent) : undefined;
    if (parent) {
      parent.children.push(tool);
      return;
    }
    this.open = null;
    this.release();
    this.run ??= { calls: [], group: null };
    this.run.calls.push(tool);
    if (this.run.calls.length === 2) this.run.group = this.group(this.run.calls[0]);
    if (!this.run.group) {
      this.items.push(tool);
      return;
    }
    tool.group = this.run.group;
    this.run.group.calls.push(tool);
  }

  group(first: Tool) {
    const group = new Group();
    group.calls.push(first);
    first.group = group;
    this.items[this.items.lastIndexOf(first)] = group;
    return group;
  }

  start(start: Notifications["tool_started"]) {
    const tool = this.tools.get(start.call_id);
    if (!tool) return;
    tool.state = "running";
    tool.time = start.started_ms;
    tool.startedMs = start.started_ms;
    tool.actions = start.actions;
    this.seen(tool.time);
  }

  output(call: string, text: string) {
    const tool = this.tools.get(call);
    if (!tool) return;
    tool.raw += text;
    if (this.streaming) schedule(tool);
    else tool.sync();
  }

  progress(update: Notifications["tool_progress"]) {
    const tool = this.tools.get(update.call_id);
    if (!tool) return;
    tool.progress = update.text;
    tool.progressDisplay = update.display.text ? update.display : null;
  }

  result(result: Notifications["tool_result"]) {
    const tool = this.tools.get(result.call_id);
    if (!tool) return;
    tool.time ||= result.time;
    tool.elapsedMs = result.elapsed_ms;
    tool.actions = [];
    tool.progress = "";
    tool.progressDisplay = null;
    tool.summary = result.summary;
    tool.body = result.body;
    tool.outputFolds.retain(result.body);
    tool.streaming = false;
    tool.state = result.is_error ? "failed" : "done";
    tool.present();
    this.seen(result.time);
  }
}

export function accepts(message: Notification): message is TranscriptMessage {
  return METHODS.has(message.method) || message.method === "replay_started" || message.method === "replay_ended";
}

/** The job that runs the call `id` in the background, if any. */
export function jobOf(jobs: Map<string, Job>, id: string): Job | undefined {
  for (const job of jobs.values()) if (job.call_id === id) return job;
}

/** A call's state, counting the job that it moved to the background. */
export function stateOf(jobs: Map<string, Job>, tool: Tool): Tool["state"] {
  const job = jobOf(jobs, tool.call.call_id);
  if (!job) return tool.state;
  if (!job.status) return "running";
  return jobFailed(job) ? "failed" : "done";
}

/** A call's state as it shows, which keeps the running look while `held` is `running`. */
export function shownState(jobs: Map<string, Job>, tool: Tool): Tool["state"] {
  return tool.held === "running" ? "running" : stateOf(jobs, tool);
}

/** Elapsed milliseconds for a tool call, using its background job duration when available. */
export function toolElapsedMs(
  tool: Pick<Tool, "startedMs" | "elapsedMs">,
  job: Job | undefined,
  state: Tool["state"],
  now: number,
): number | null {
  if (state === "running") {
    const started = tool.startedMs ?? job?.started_ms ?? null;
    return started != null ? now - started : null;
  }
  if (job?.status && job.ended_ms != null && job.ended_ms >= job.started_ms) {
    return job.ended_ms - job.started_ms;
  }
  return tool.elapsedMs;
}

export function jobFailed(job: Job) {
  return job.status === "failed";
}

export interface TranscriptHost {
  /** Whether the agent runs. */
  running(): boolean;
  /** Requests a page of the replay that ends at the id `to`. `failed` runs when the request fails. */
  fetch(to: number, failed: () => void): void;
}

/** The transcript of one agent, built from its messages. */
export class Transcript {
  items = $state<Item[]>([]);
  /** Whether a replay is in progress. Its messages build when it ends. */
  replaying = $state(false);
  /** Counts the text, thinking, and tool results that arrive outside a replay. Hidden thinking does not count. */
  outputs = $state(0);
  /** Older chunks that wait to be built, or -1 when there are none and none to fetch. */
  older = $state(-1);
  /** Increments on each change of the older history, so that the edge observer checks again. */
  olderTick = $state(0);
  /** Counts the times the transcript started again, after which a view goes to its end. */
  resets = $state(0);
  /** Counts reconnect refreshes that update items without resetting scroll. */
  refreshes = $state(0);
  readonly tools = new Map<string, Tool>();

  #main: Builder;
  #prepending = false;
  #refreshing = false;
  #buffer: Built[] | null = null;
  #chunks: Chunk[] = [];
  /** The id where the loaded history starts, or null when nothing is loaded. */
  #from: number | null = null;
  #fetching = false;
  #stop: () => void;

  constructor(readonly host: TranscriptHost) {
    this.#main = new Builder(this, this.items, 0, true);
    // A change of the options opens or closes every call and thought.
    this.#stop = $effect.root(() => {
      $effect(() => {
        const expanded = app.options.tools === "expanded";
        const grouped = app.options.tools === "coalesced";
        const open = (calls: Tool[]) => {
          for (const tool of calls) {
            tool.open = expanded;
            tool.groupOpen = false;
            if (grouped) tool.present();
            open(tool.children);
          }
        };
        untrack(() => {
          for (const item of this.items) {
            if (item.kind === "tool") open([item]);
            else if (item.kind === "group") {
              open(item.calls);
            }
          }
        });
      });
      $effect(() => {
        const expanded = app.options.thinking === "expanded";
        untrack(() => {
          for (const item of this.items) if (item.kind === "thinking") item.open = expanded;
        });
      });
    });
  }

  dispose() {
    for (const tool of this.tools.values()) tool.dispose();
    this.#stop();
  }

  handle(message: TranscriptMessage) {
    if (message.method === "replay_started") return this.#replayStart(message.params);
    if (message.method === "replay_ended") return this.#replayEnd(message.params);
    if (this.#buffer) this.#buffer.push(message);
    else {
      this.#main.handle(message);
      if (isOutput(message)) this.outputs += 1;
    }
  }

  clear() {
    flush();
    for (const tool of this.tools.values()) tool.dispose();
    this.tools.clear();
    this.items = [];
    this.replaying = false;
    this.resets += 1;
    this.#main = new Builder(this, this.items, 0, true);
    this.#prepending = false;
    this.#refreshing = false;
    this.#buffer = null;
    this.#chunks = [];
    this.#from = null;
    this.#fetching = false;
    this.#countOlder();
  }

  note(level: string, text: string) {
    this.#main.aside(new Notice(level, { "text/plain": text }));
  }

  /** Ends the text in progress, since the run that streamed it ended. */
  endRun() {
    this.#main.open = null;
    this.#main.settle();
    this.#main.release();
  }

  prompt(text: string, time: number, images: Image[] = []) {
    this.#main.user(text, time, "", images);
  }

  /** Shows that a message is missing. */
  missing() {
    this.#main.aside(new Post("jig", "A message is missing here"));
  }

  /** Opens the call `id` and scrolls it into view within `root`. */
  async showTool(id: string, root: ParentNode = document) {
    const tool = this.tools.get(id);
    if (!tool) return;
    tool.open = true;
    await tick();
    root.querySelector(`[data-call="${CSS.escape(id)}"]`)?.scrollIntoView({ block: "nearest" });
  }

  /**
   * Builds the next batch of older chunks above the transcript, or fetches
   * the next page. Returns whether the transcript grew.
   */
  buildOlder(): boolean {
    if (this.#chunks.length === 0) {
      if (this.#from && !this.#fetching) {
        this.#fetching = true;
        this.host.fetch(this.#from - 1, () => (this.#fetching = false));
      }
      return false;
    }
    const built: Item[] = [];
    for (let count = 0; this.#chunks.length > 0 && (built.length === 0 || count < REPLAY_PAGE);) {
      const chunk = this.#chunks.pop()!;
      const items: Item[] = [];
      const builder = new Builder(this, items, chunk.latest, false, new Map());
      for (const message of chunk.messages) builder.handle(message);
      builder.settle();
      for (const [id, tool] of builder.tools) if (!this.tools.has(id)) this.tools.set(id, tool);
      join(items, built, null);
      built.unshift(...items);
      count += chunk.messages.length;
    }
    join(built, this.items, this.#main.run);
    this.items.unshift(...built);
    this.#countOlder();
    return true;
  }

  #countOlder() {
    this.older = this.#chunks.length > 0 || this.#from ? this.#chunks.length : -1;
    this.olderTick += 1;
  }

  #replayStart({ to }: ReplayPage) {
    const prepend = this.#from !== null && (to === null ? this.#fetching : to < this.#from);
    if (!prepend) {
      this.#refreshing = this.items.length > 0;
      if (!this.#refreshing) {
        const notices = this.items.concat(this.#main.held).filter((item) => item.kind === "notice");
        this.clear();
        this.#main.held = notices;
        this.replaying = true;
      }
    }
    this.#prepending = prepend;
    this.#buffer = [];
  }

  #replayEnd({ from }: ReplayPage) {
    const chunks = chunkReplay(this.#buffer ?? []);
    this.#buffer = null;
    if (this.#prepending) {
      this.#from = from;
      this.#prepending = false;
      this.#fetching = false;
      this.#chunks = chunks.concat(this.#chunks);
      this.#countOlder();
      return;
    }
    let first = chunks.length;
    for (let count = 0; first > 0 && count < REPLAY_TAIL;) count += chunks[--first].messages.length;
    const refreshing = this.#refreshing;
    this.#refreshing = false;
    if (!refreshing) {
      this.#from = from;
      this.#chunks = chunks.slice(0, first);
      const main = this.#main;
      if (first < chunks.length) main.latest = chunks[first].latest;
      main.streaming = false;
      for (const chunk of chunks.slice(first)) for (const message of chunk.messages) main.handle(message);
      main.streaming = true;
      this.replaying = false;
      main.release();
      this.resets += 1;
      this.#countOlder();
      return;
    }
    this.#applyRefresh(chunks, first, from);
  }

  #applyRefresh(chunks: Chunk[], first: number, from: number | null) {
    flush();
    const nextItems: Item[] = [];
    const nextTools = new Map<string, Tool>();
    const nextMain = new Builder(this, nextItems, first < chunks.length ? chunks[first].latest : 0, false, nextTools);
    nextMain.held = this.items.concat(this.#main.held).filter((item) => item.kind === "notice");
    for (const chunk of chunks.slice(first)) for (const message of chunk.messages) nextMain.handle(message);
    nextMain.streaming = true;
    nextMain.release();
    if (!this.host.running()) {
      nextMain.open = null;
      nextMain.settle();
    }

    for (const [id, nextTool] of nextTools) {
      const prev = this.tools.get(id);
      if (!prev) continue;
      nextTool.open = prev.open;
      nextTool.groupOpen = prev.groupOpen;
      nextTool.inputFull = prev.inputFull;
      nextTool.outputFull = prev.outputFull;
    }

    const base = findOverlap(this.items, nextItems, (from ?? 0) > 0 || first > 0);
    if (base >= 0) {
      let matched = 0;
      while (
        base + matched < this.items.length &&
        matched < nextItems.length &&
        !isActiveTail(nextMain, nextItems[matched]) &&
        sameItem(this.items[base + matched], nextItems[matched])
      ) {
        matched += 1;
      }

      if (base + matched === this.items.length && matched === nextItems.length) {
        for (const tool of nextTools.values()) tool.dispose();
        nextMain.items = this.items;
        nextMain.tools = this.tools;
        this.#main = nextMain;
        return;
      }

      const removed = this.items.slice(base + matched);
      const skipped = nextItems.slice(0, matched);
      const added = nextItems.slice(matched);
      restoreAgentMessageExpansion(removed, added);
      collectTools(removed, (tool) => {
        tool.dispose();
        this.tools.delete(tool.call.call_id);
      });
      collectTools(skipped, (tool) => tool.dispose());
      collectTools(added, (tool) => this.tools.set(tool.call.call_id, tool));

      this.items.splice(base + matched, removed.length, ...added);
      this.refreshes += 1;
      nextMain.items = this.items;
      nextMain.tools = this.tools;
      this.#main = nextMain;
      if (base === 0) {
        this.#chunks = chunks.slice(0, first);
        this.#from = from;
        this.#countOlder();
      }
      if (added.some(isOutputItem)) this.outputs += 1;
      return;
    }

    restoreAgentMessageExpansion(this.items, nextItems);
    for (const tool of this.tools.values()) tool.dispose();
    this.tools.clear();
    for (const [id, tool] of nextTools) this.tools.set(id, tool);
    this.items.splice(0, this.items.length, ...nextItems);
    this.refreshes += 1;
    nextMain.items = this.items;
    nextMain.tools = this.tools;
    this.#main = nextMain;
    this.#chunks = chunks.slice(0, first);
    this.#from = from;
    this.#countOlder();
  }
}

function restoreAgentMessageExpansion(previous: Item[], incoming: Item[]) {
  const byTime = new Map<number, User[]>();
  for (const item of previous) {
    if (item.kind !== "user" || !item.from) continue;
    const messages = byTime.get(item.time);
    if (messages) messages.push(item);
    else byTime.set(item.time, [item]);
  }
  for (const item of incoming) {
    if (item.kind !== "user" || !item.from) continue;
    const messages = byTime.get(item.time);
    if (!messages) continue;
    const index = messages.findIndex((message) => sameItem(message, item));
    if (index < 0) continue;
    item.open = messages[index].open;
    messages.splice(index, 1);
  }
}

function isActiveTail(main: Builder, item: Item): boolean {
  if (item === main.open) return true;
  if (!main.run) return false;
  if (item === main.run.group) return true;
  return item.kind === "tool" && main.run.calls.includes(item);
}

function collectTools(items: Item[], visit: (tool: Tool) => void) {
  const walk = (tool: Tool) => {
    visit(tool);
    for (const child of tool.children) walk(child);
  };
  for (const item of items) {
    if (item.kind === "tool") walk(item);
    else if (item.kind === "group") for (const call of item.calls) walk(call);
  }
}

function isOutputItem(item: Item): boolean {
  switch (item.kind) {
    case "assistant":
    case "display":
    case "post":
    case "tool":
    case "group":
      return true;
    case "thinking":
      return app.options.thinking !== "hidden";
    default:
      return false;
  }
}

function findOverlap(existing: Item[], incoming: Item[], hasOlder: boolean): number {
  if (existing.length === 0 || incoming.length === 0) return -1;
  if (sameItem(existing[0], incoming[0])) return 0;
  if (!hasOlder) return -1;
  for (let i = existing.length - 1; i >= 1; i -= 1) {
    if (!sameItem(existing[i], incoming[0])) continue;
    if (incoming.length >= 2) {
      if (i + 1 < existing.length && sameItem(existing[i + 1], incoming[1])) return i;
    } else if (i === existing.length - 1) {
      return i;
    }
  }
  return -1;
}

function sameJson(a: unknown, b: unknown): boolean {
  return a === b || JSON.stringify(a) === JSON.stringify(b);
}

function sameTool(a: Tool, b: Tool): boolean {
  if (
    a.call.call_id !== b.call.call_id ||
    a.state !== b.state ||
    a.streaming !== b.streaming ||
    a.elapsedMs !== b.elapsedMs ||
    a.progress !== b.progress ||
    a.children.length !== b.children.length
  ) {
    return false;
  }
  const active = a.state === "pending" || a.state === "running";
  if ((active || (a.body.length === 0 && b.body.length === 0)) && a.raw !== b.raw) {
    return false;
  }
  if (
    !sameJson(a.summary, b.summary) ||
    !sameJson(a.body, b.body) ||
    !sameJson(a.call.summary, b.call.summary) ||
    !sameJson(a.call.body, b.call.body)
  ) {
    return false;
  }
  return a.children.every((child, index) => sameTool(child, b.children[index]));
}

function sameItem(a: Item, b: Item): boolean {
  if (a.kind !== b.kind) return false;
  switch (a.kind) {
    case "user": {
      const other = b as User;
      const sameTime = a.from ? a.time === other.time : Math.abs(a.time - other.time) < 60_000;
      return a.text === other.text && a.from === other.from && sameTime && sameJson(a.images, other.images);
    }
    case "divider":
      return a.text === (b as Divider).text;
    case "notice": {
      const other = b as Notice;
      return a.level === other.level && a.text === other.text;
    }
    case "post": {
      const other = b as Post;
      return a.label === other.label && a.text === other.text;
    }
    case "display": {
      const other = b as Display;
      return a.time === other.time && sameJson(a.parts, other.parts);
    }
    case "assistant":
    case "thinking": {
      const other = b as Text;
      return a.raw === other.raw;
    }
    case "tool":
      return sameTool(a, b as Tool);
    case "group": {
      const other = b as Group;
      return a.calls.length === other.calls.length && a.calls.every((call, index) => sameTool(call, other.calls[index]));
    }
  }
}

function isOutput(message: Built) {
  switch (message.method) {
    case "text_delta": case "tool_result": case "display": case "post": return true;
    case "thinking_delta": return app.options.thinking !== "hidden";
    case "reply":
      return Boolean(message.params.text.trim()) ||
        (Boolean(message.params.thinking.trim()) && app.options.thinking !== "hidden");
    default: return false;
  }
}

// Puts the calls at the start of `newer` in one group with the calls at the
// end of `older`, as a single build of both would. `run` is the run that
// `newer` builds into, if any.
function join(older: Item[], newer: Item[], run: Builder["run"]) {
  const quiet = (item: Item) => item.kind === "thinking" && app.options.thinking === "hidden";
  let last = older.length - 1;
  while (last >= 0 && quiet(older[last])) last -= 1;
  let first = 0;
  while (first < newer.length && quiet(newer[first])) first += 1;
  const before = older[last];
  const after = newer[first];
  if (!before || !after) return;
  if (before.kind !== "tool" && before.kind !== "group") return;
  if (after.kind !== "tool" && after.kind !== "group") return;

  const calls = before.kind === "group" ? before.calls : [before];
  let group: Group;
  if (after.kind === "group") group = after;
  else {
    group = new Group();
    group.current = run?.calls[0] === after;
    group.calls.push(after);
  }

  group.calls.unshift(...calls);
  for (const tool of group.calls) tool.group = group;
  if (run && run.calls[0] === group.calls[calls.length]) {
    run.calls.unshift(...calls);
    run.group = group;
  }
  older[last] = group;
  newer.splice(first, 1);
}

// Splits the messages where the builder's state starts again: at a prompt,
// or at a reply after assistant text and before any call, so that no text
// item or group of calls spans two chunks.
function chunkReplay(messages: Built[]): Chunk[] {
  const chunks: Chunk[] = [];
  let start = 0;
  let latestBefore = 0;
  let latestSeen = 0;
  let afterText = false;
  messages.forEach((message, index) => {
    const prompt = message.method === "user_message";
    if (index > start && (prompt || (startsReply(message) && afterText))) {
      chunks.push({ messages: messages.slice(start, index), latest: latestBefore });
      start = index;
      latestBefore = latestSeen;
    }
    if (hasReplyText(message) || message.method === "compaction" || message.method === "display") afterText = true;
    else if (message.method === "tool_call" || prompt) afterText = false;
    const time = messageTime(message);
    if (time > 0) latestSeen = Math.max(latestSeen, time);
  });
  if (start < messages.length) chunks.push({ messages: messages.slice(start), latest: latestBefore });
  return chunks;
}

function startsReply(message: Built) {
  return message.method === "reply_started" || message.method === "reply";
}

function hasReplyText(message: Built) {
  switch (message.method) {
    case "text_delta": return message.params.trim().length > 0;
    case "reply": return message.params.text.trim().length > 0;
    default: return false;
  }
}

function messageTime(message: Built) {
  switch (message.method) {
    case "tool_started": return message.params.started_ms;
    case "user_message": case "reply_started": case "reply": case "tool_result": case "display": return message.params.time ?? 0;
    default: return 0;
  }
}

function formatCompaction(done: Compaction) {
  const k = (n: number) => Math.floor((n + 500) / 1000);
  const base = `Compacted from ${k(done.tokens_before)}k to ${k(done.tokens_after)}k tokens`;
  return done.elapsed_ms == null ? base : `${base} in ${formatElapsed(done.elapsed_ms)}`;
}

export function clock(time: number, withDate: boolean) {
  const date = new Date(time);
  const pad = (number: number) => String(number).padStart(2, "0");
  const hours = `${pad(date.getHours())}:${pad(date.getMinutes())}`;
  if (!withDate) return hours;
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${hours}`;
}
