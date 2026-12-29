import { tick, untrack } from "svelte";
import type {
  AttachmentOccurrence,
  AttachmentPayload,
  Available,
  Block,
  Bundle,
  Compaction,
  Image,
  Job,
  Notifications,
  Part,
  ReplayPage,
} from "$protocol";
import { Folds, Tabs } from "../parts.svelte.ts";
import type { Notification } from "../rpc.ts";
import { app } from "../state.svelte.ts";
import { formatElapsed } from "../time.svelte.ts";
import { Fade } from "./fade.ts";
import { Flow } from "./flow.ts";
import {
  coldest, eachTool, gapsFor, idsOf, regroup, sizeOf, trimGap, ungroup, type EntryRange,
} from "./pages.ts";

export type { EntryRange };

const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");

type Call = Notifications["tool_call"];

/** An item for an entry of the transcript. */
class Entry {
  /** The entry's id, or null when the core cannot send the entry again. */
  id: number | null = null;
  /** When the item last showed, as a count of `Transcript.see` calls. */
  seen = 0;
}

/** Entries that are not loaded. */
export class Gap {
  readonly kind = "gap";
  /** Whether the core could not send the entries. */
  failed = $state(false);
  constructor(readonly from: number, readonly to: number, readonly height: number) {}
}

export function imagesOf(payloads: AttachmentPayload[] = []): Image[] {
  const out: Image[] = [];
  for (const payload of payloads) {
    if ("image" in payload) out.push(payload.image);
    else if ("reference" in payload && "image" in payload.reference.content) out.push(payload.reference.content.image);
  }
  return out;
}

export class User extends Entry {
  readonly kind = "user";
  open = $state(false);
  readonly images: Image[];
  /** `from` is the id of the agent that sent the text, or empty for the user. */
  constructor(
    readonly text: string,
    readonly time: number,
    readonly from = "",
    readonly occurrences: AttachmentOccurrence[] = [],
    readonly payloads: AttachmentPayload[] = [],
  ) {
    super();
    this.images = imagesOf(payloads);
  }
}

export class Divider extends Entry {
  readonly kind = "divider";
  constructor(readonly text: string) {
    super();
  }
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

export class Post extends Entry {
  readonly kind = "post";
  open = $state(false);
  constructor(readonly label: string, readonly text: string) {
    super();
  }
}

export class Display extends Entry {
  readonly kind = "display";
  open = $state(true);
  folds = new Folds();
  tabs = new Tabs();
  constructor(readonly parts: Part[], readonly time: number) {
    super();
  }
}

export class Text extends Entry {
  text = $state("");
  open = $state(app.options.thinking === "expanded");
  /** The whole text, ahead of `text` while it streams. */
  raw = "";
  readonly #flow = new Flow();
  readonly #fade = new Fade();
  #flowing = false;
  /** Whether no more text arrives. */
  ended = $state(false);
  constructor(readonly kind: "assistant" | "thinking", readonly time: number) {
    super();
  }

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

export class Tool extends Entry {
  readonly kind = "tool";
  /** The id of the result, or null before it arrives. */
  resultId: number | null = null;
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
  inputFolds = new Folds();
  outputFolds = new Folds();
  inputTabs = new Tabs();
  outputTabs = new Tabs();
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
    super();
    this.id = call.id ?? null;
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

export type Item = User | Divider | Notice | Post | Display | Text | Tool | Group | Gap;

/** The messages that build the transcript. */
const METHODS = new Set<string>([
  "user_message", "reply_started", "reply", "reply_finished", "thinking_delta", "text_delta", "stream_discarded",
  "tool_call", "tool_started", "tool_output", "tool_progress", "tool_result", "notice", "post", "display", "compaction",
]);

type Built = Extract<Notification, {
  method:
    | "user_message" | "reply_started" | "reply" | "reply_finished" | "thinking_delta" | "text_delta" | "stream_discarded"
    | "tool_call" | "tool_started" | "tool_output" | "tool_progress" | "tool_result" | "notice" | "post" | "display" | "compaction";
}>;

export type TranscriptMessage = Built | Extract<Notification, { method: "replay_started" | "replay_ended" }>;

// Display records requested per replay page.
export const REPLAY_PAGE = 120;
/** The most bytes of a transcript that stay loaded, apart from what is on screen. */
export const MAX_LOADED_BYTES = 16 * 1024 * 1024;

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
  /** The items of the reply that has no id yet. */
  parts: (Text | Tool)[] = [];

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
        this.#finishReply(message.params.id ?? null);
        break;
      case "reply_finished": this.#finishReply(message.params.id ?? null); break;
      case "user_message": {
        const { id, text, time, occurrences, payloads } = message.params;
        this.user(id ?? null, text ?? "", time ?? 0, "", occurrences, payloads);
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
        this.aside(new Display(message.params.parts, message.params.time), message.params.id);
        break;
      case "compaction":
        this.aside(new Divider(formatCompaction(message.params)), message.params.id);
        break;
    }
  }

  #startReply(time: number) {
    this.open = null;
    this.release();
    this.replyTime = time;
    this.parts = [];
    this.seen(time);
  }

  #finishReply(id: number | null) {
    for (const part of this.parts.splice(0)) part.id ??= id;
  }

  seen(time: number) {
    if (time > 0) this.latest = Math.max(this.latest, time);
  }

  release() {
    for (const item of this.held.splice(0)) this.items.push(item);
  }

  // A notice that arrives while a reply streams waits below it.
  aside(item: Notice | Post | Display | Divider | User, id: number | null = null) {
    if (item.kind !== "notice") item.id = id ?? null;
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
        this.aside(new User(text, time, from), post.id);
        return;
      }
      return this.user(post.id ?? null, text, time, from);
    }
    this.seen(time);
    this.aside(new Post(name || origin, text), post.id);
  }

  user(
    id: number | null,
    text: string,
    time: number,
    from = "",
    occurrences: AttachmentOccurrence[] = [],
    payloads: AttachmentPayload[] = [],
  ) {
    this.open = null;
    this.release();
    this.settle();
    const divider = app.options.divider;
    if (divider > 0 && this.latest > 0 && time - this.latest > divider * 1000) {
      const newDay = new Date(this.latest).toDateString() !== new Date(time).toDateString();
      const line = new Divider(clock(time, newDay));
      line.id = id;
      this.items.push(line);
    }
    this.seen(time);
    const user = new User(text, time, from, occurrences, payloads);
    user.id = id;
    this.items.push(user);
  }

  delta(kind: Text["kind"], text: string) {
    if (this.open?.kind !== kind && !text.trim()) return;
    if (kind === "assistant" || app.options.thinking !== "hidden") this.settle();
    if (this.open?.kind !== kind) {
      this.release();
      this.open = new Text(kind, kind === "assistant" ? this.replyTime : 0);
      this.items.push(this.open);
      this.parts.push(this.open);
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
      existing.id ??= call.id ?? null;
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
    if (!call.parent) this.parts.push(tool);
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
    tool.resultId = result.id ?? null;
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

/** The streamed output, while it shows in place of the result. */
export function liveOutput(jobs: Map<string, Job>, tool: Tool): string {
  const job = jobOf(jobs, tool.call.call_id);
  const result = job ? job.result : tool.body;
  return shownState(jobs, tool) === "running" || result.length === 0 ? tool.output : "";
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
  /** Requests a page of the entries in `range`. `failed` runs when the request fails. */
  fetch(range: EntryRange, failed: () => void): void;
}

/** The transcript of one agent, built from its messages. */
export class Transcript {
  items = $state<Item[]>([]);
  /** Whether a replay is in progress. Its messages build when it ends. */
  replaying = $state(false);
  /** Counts the text, thinking, and tool results that arrive outside a replay. Hidden thinking does not count. */
  outputs = $state(0);
  /** Counts the times the transcript started again, after which a view goes to its end. */
  resets = $state(0);
  /** Counts the changes to loaded entries and gaps, after which a view restores its place. */
  placed = $state(0);
  readonly tools = new Map<string, Tool>();

  #main: Builder;
  #buffer: Built[] | null = null;
  /** The entries that the pending request asks for. */
  #loading: EntryRange | null = null;
  /** The last id that the end of the transcript covers. */
  #last: number | null = null;
  #seenCount = 0;
  /** How the user left the items that are not loaded. */
  readonly #left = new Map<string, Left>();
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
    if (message.method === "replay_started") return this.#replayStart();
    if (message.method === "replay_ended") return this.#replayEnd(message.params);
    if (this.#buffer) this.#buffer.push(message);
    else {
      this.#main.handle(message);
      const id = idOf(message);
      if (id !== null) this.#last = Math.max(this.#last ?? 0, id);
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
    this.#buffer = null;
    this.#loading = null;
    this.#last = null;
    this.#left.clear();
  }

  note(level: string, text: string) {
    this.#main.aside(new Notice(level, { "text/plain": text }));
  }

  /** Ends the text in progress, since the turn that streamed it ended. */
  endTurn() {
    this.#main.open = null;
    this.#main.settle();
    this.#main.release();
  }

  prompt(text: string, time: number, occurrences: AttachmentOccurrence[] = [], payloads: AttachmentPayload[] = []) {
    this.#main.user(null, text, time, "", occurrences, payloads);
  }

  /** Shows that a message with the id `id` is missing. An id leaves a gap, which can load. */
  missing(id: number | null) {
    if (id === null) return this.#main.aside(new Post("jig", "A message is missing here"));
    this.endTurn();
    this.items.push(...gapsFor(id, id));
    this.#last = Math.max(this.#last ?? 0, id);
    this.placed += 1;
  }

  /** Opens the call `id` and scrolls it into view within `root`. */
  async showTool(id: string, root: ParentNode = document) {
    const tool = this.tools.get(id);
    if (!tool) return;
    tool.open = true;
    await tick();
    root.querySelector(`[data-call="${CSS.escape(id)}"]`)?.scrollIntoView({ block: "nearest" });
  }

  /** Requests a page of `range` unless a request is pending or the core cannot send its end. */
  load(range: EntryRange) {
    if (this.#loading) return;
    const at = range.from ?? range.to;
    if (!this.items.some((item) => item.kind === "gap" && !item.failed && item.from <= at && item.to >= at)) return;
    this.#loading = range;
    this.host.fetch(range, () => {
      if (this.#loading !== range) return;
      this.#loading = null;
      for (const item of this.items) if (item.kind === "gap" && item.from <= at && item.to >= at) item.failed = true;
      this.placed += 1;
    });
  }

  /** Records that `items` are on screen. */
  see(items: Iterable<Item>) {
    this.#seenCount += 1;
    for (const item of items) {
      if (item.kind === "group") for (const call of item.calls) call.seen = this.#seenCount;
      else if (item.kind !== "gap" && item.kind !== "notice") item.seen = this.#seenCount;
    }
  }

  /** About how many bytes the loaded items hold. */
  size() {
    return this.items.reduce((total, item) => total + sizeOf(item), 0);
  }

  /**
   * Replaces the items that showed least recently with gaps until at most
   * `limit` bytes stay loaded. Leaves the items of `keep`. `measure` returns
   * the height of items in pixels.
   */
  unload(limit: number, keep: Set<Item>, measure: (items: Item[]) => number | undefined) {
    let size = this.size();
    if (size <= limit) return;
    let changed = false;
    while (size > limit) {
      const cold = coldest(this.items, keep);
      if (!cold) break;
      const removed = this.items.slice(cold.index, cold.index + cold.count);
      const gap = new Gap(cold.from, cold.to, measure(removed) ?? gapsFor(cold.from, cold.to)[0].height);
      const keys = keysOf(ungroup(removed));
      for (const [key, item] of keys) if (wasChanged(item)) this.#left.set(key, leftOf(item));
      this.#dropTools(removed);
      this.items.splice(cold.index, cold.count, gap);
      size -= removed.reduce((total, item) => total + sizeOf(item), 0);
      changed = true;
    }
    if (changed) this.placed += 1;
  }

  #dropTools(items: Item[]) {
    eachTool(items, (tool) => {
      tool.dispose();
      if (this.tools.get(tool.call.call_id) === tool) this.tools.delete(tool.call.call_id);
    });
  }

  #replayStart() {
    this.replaying = this.items.every((item) => item.kind === "notice");
    this.#buffer = [];
  }

  #replayEnd(page: ReplayPage) {
    const messages = this.#buffer ?? [];
    this.#buffer = null;
    const wanted = this.#loading;
    if (page.to === null ? wanted !== null : page.to !== page.last) {
      this.#loading = null;
      this.#fill(settled(wanted, page), messages);
    } else {
      const at = wanted?.from ?? wanted?.to;
      if (at !== undefined && at >= (page.from ?? 0)) this.#loading = null;
      this.#replaceEnd(page, messages);
    }
    this.replaying = false;
  }

  /** Fills the gaps that `page` overlaps with its entries. */
  #fill(page: { from: number; to: number }, messages: Built[]) {
    const items = ungroup(this.items);
    const overlaps = (item: Item): item is Gap => item.kind === "gap" && item.from <= page.to && item.to >= page.from;
    const start = items.findIndex(overlaps);
    if (start < 0) return;
    const end = items.findLastIndex(overlaps) + 1;
    const first = items[start] as Gap;
    const last = items[end - 1] as Gap;
    const builder = new Builder(this, [], latestBefore(items, start), false, new Map());
    for (const message of messages) {
      builder.handle(message);
      if (message.method !== "tool_result") continue;
      const { id, call_id } = message.params;
      if (this.tools.get(call_id)?.resultId === null && id !== null && id >= first.from && id <= last.to) {
        this.#main.handle(message);
      }
    }
    builder.release();
    const built = ungroup(builder.items).filter((item) => {
      const ids = idsOf(item);
      return ids && ids.from >= first.from && ids.from <= last.to;
    });
    this.#place(items, start, end, built, [
      trimGap(first, first.from, page.from - 1),
      trimGap(last, page.to + 1, last.to),
    ], builder.tools);
  }

  /** Replaces the entries from the start of `page` to the end of the transcript. */
  #replaceEnd(page: ReplayPage, messages: Built[]) {
    flush();
    const fresh = this.items.every((item) => item.kind === "notice");
    const from = page.from ?? 0;
    const items = ungroup(this.items.concat(this.#main.held));
    const ids = items.map(idsOf);
    let start = ids.findIndex((range) => range && range.to >= from);
    if (from === 0) start = 0;
    else if (start < 0) start = ids.findLastIndex((range) => range !== null) + 1;

    const builder = new Builder(this, [], latestBefore(items, start), false, new Map());
    for (const message of messages) builder.handle(message);
    builder.release();
    builder.streaming = true;
    if (!this.host.running()) {
      builder.open = null;
      builder.settle();
    }
    const first = items[start];
    const covered = this.#last === null ? 0 : this.#last + 1;
    const before = first?.kind === "gap" && first.from < from
      ? trimGap(first, first.from, from - 1)
      : covered < from ? gapsFor(covered, from - 1) : [];
    this.#main = builder;
    this.#last = page.last ?? null;
    for (const item of items) if (item.kind === "gap") item.failed = false;
    this.#place(items, start, items.length, ungroup(builder.items), [before, []], builder.tools);
    builder.tools = this.tools;
    if (fresh) this.resets += 1;
  }

  /**
   * Replaces the items from `start` to `end` with `built` between two lists
   * of gaps. Keeps the items that `built` repeats, and how the user left them.
   */
  #place(items: Item[], start: number, end: number, built: Item[], [before, after]: Gap[][], tools: Map<string, Tool>) {
    const removed = items.slice(start, end);
    const old = keysOf(removed);
    let added = false;
    const next: Item[] = [];
    const reused = new Set<Item>();
    const byItem = new Map([...keysOf(built)].map(([key, item]) => [item, key]));
    for (const item of built) {
      const key = byItem.get(item);
      const previous = key === undefined ? undefined : old.get(key);
      if (previous && !isActiveTail(this.#main, item) && sameItem(previous, item)) {
        reused.add(previous);
        eachTool([item], (tool) => {
          tool.dispose();
          tools.delete(tool.call.call_id);
        });
        next.push(previous);
        continue;
      }
      if (previous) restore(item, leftOf(previous));
      else if (key !== undefined) {
        const left = this.#left.get(key);
        if (left) restore(item, left);
        this.#left.delete(key);
      }
      added ||= isOutputItem(item);
      next.push(item);
    }
    const kept = removed.filter((item) => item.kind === "notice");
    if (before.length + after.length === 0 && next.length + kept.length === removed.length && next.every((item, index) => item === removed[index])) {
      this.#main.items = this.items;
      return;
    }
    if (added && end === items.length) this.outputs += 1;
    this.#dropTools(removed.filter((item) => !reused.has(item)));
    for (const [id, tool] of tools) if (!this.tools.has(id)) this.tools.set(id, tool);
    items.splice(start, end - start, ...before, ...next, ...kept, ...after);
    this.items = regroup(items);
    this.#main.items = this.items;
    this.#continueRun();
    this.placed += 1;
  }

  /** Continues the unfinished run of calls in the group that now holds them. */
  #continueRun() {
    const { run } = this.#main;
    const tool = run?.calls.at(-1);
    if (!run || !tool) return;
    run.group = tool.group;
    run.calls = tool.group ? [...tool.group.calls] : [tool];
    if (run.group) run.group.current = true;
  }
}

/** How the user left an item. */
type Left = Partial<Pick<Tool, "open" | "groupOpen" | "inputFull" | "outputFull" | "inputFolds" | "outputFolds" | "inputTabs" | "outputTabs">
  & Pick<Display, "folds" | "tabs">>;

function leftOf(item: Item): Left {
  switch (item.kind) {
    case "tool": {
      const { open, groupOpen, inputFull, outputFull, inputFolds, outputFolds, inputTabs, outputTabs } = item;
      return { open, groupOpen, inputFull, outputFull, inputFolds, outputFolds, inputTabs, outputTabs };
    }
    case "display": return { open: item.open, folds: item.folds, tabs: item.tabs };
    case "user": case "post": case "thinking": return { open: item.open };
    default: return {};
  }
}

function restore(item: Item, left: Left) {
  if (item.kind === "gap" || item.kind === "group" || item.kind === "notice" || item.kind === "divider") return;
  Object.assign(item, left);
  if (item.kind !== "tool") return;
  item.inputFolds.retain(item.call.body);
  item.outputFolds.retain(item.body);
}

function wasChanged(item: Item): boolean {
  switch (item.kind) {
    case "tool":
      return item.open !== (app.options.tools === "expanded") || item.groupOpen || item.inputFull || item.outputFull ||
        [item.inputFolds, item.outputFolds, item.inputTabs, item.outputTabs].some((choices) => choices.size > 0);
    case "display": return !item.open || item.folds.size > 0 || item.tabs.size > 0;
    case "thinking": return item.open !== (app.options.thinking === "expanded");
    case "user": case "post": return item.open;
    default: return false;
  }
}

/** Identifies each item and nested call by its call id, or by its entry id, kind, and place in the entry. */
function keysOf(items: Item[]): Map<string, Item> {
  const keys = new Map<string, Item>();
  const add = (base: string, item: Item) => {
    let key = base;
    for (let count = 1; keys.has(key); count += 1) key = `${base} ${count}`;
    keys.set(key, item);
  };
  eachTool(items, (tool) => add(`tool ${tool.call.call_id}`, tool));
  for (const item of items) {
    if (item.kind === "tool" || item.kind === "group" || item.kind === "gap" || item.kind === "notice") continue;
    if (item.id !== null) add(`${item.kind} ${item.id}`, item);
  }
  return keys;
}

/** The ids that `page` settles: those it holds, and requested ones next to them that do not exist. */
function settled(wanted: EntryRange | null, page: ReplayPage) {
  if (page.from === null || page.to === null) return { from: wanted?.from ?? 0, to: wanted?.to ?? 0 };
  if (!wanted) return { from: page.from, to: page.to };
  return wanted.from === undefined
    ? { from: page.from, to: Math.max(page.to, wanted.to) }
    : { from: Math.min(page.from, wanted.from), to: page.to };
}

/** The latest time among the items right before `index`. */
function latestBefore(items: Item[], index: number): number {
  for (let at = index - 1; at >= 0; at -= 1) {
    const item = items[at];
    if (item.kind === "gap") return 0;
    if ("time" in item && item.time > 0) return item.time;
  }
  return 0;
}

function idOf(message: Built): number | null {
  const { params } = message;
  return params && typeof params === "object" && "id" in params ? (params.id ?? null) : null;
}

function isActiveTail(main: Builder, item: Item): boolean {
  if (item === main.open) return true;
  if (!main.run) return false;
  if (item === main.run.group) return true;
  return item.kind === "tool" && main.run.calls.includes(item);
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
  if (a.kind !== b.kind || a.kind === "gap") return false;
  switch (a.kind) {
    case "user": {
      const other = b as User;
      return (
        a.text === other.text &&
        a.from === other.from &&
        sameJson(a.occurrences, other.occurrences) &&
        sameJson(a.payloads, other.payloads)
      );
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
