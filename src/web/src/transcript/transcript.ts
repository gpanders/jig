// The transcript builds its DOM by hand. A long session holds thousands of
// items, and a replay or a stream of deltas must not pay for a framework's
// bookkeeping on each one.

import type { Available, Compaction, Job, Notifications, Part } from "../protocol.ts";
import { request } from "../rpc.ts";
import type { Notification } from "../rpc.ts";
import { el, markdown, renderBlock, renderBody, renderMarkdownBlocks } from "../render.ts";
import { app, viewed } from "../state.svelte.ts";
import { formatElapsed, formatElapsedTenths } from "../time.svelte.ts";

const encoder = new TextEncoder();
const decoder = new TextDecoder();

// The messages that build the transcript. A replay keeps them and builds the
// newest first, so a long session shows without building all of it.
const METHODS = new Set<string>([
  "user_message", "reply_start", "thinking_delta", "text_delta", "stream_discard",
  "tool_call", "tool_start", "tool_output", "tool_result", "notice", "event", "compaction",
]);

export type TranscriptMessage = Extract<Notification, {
  method:
    | "user_message" | "reply_start" | "thinking_delta" | "text_delta" | "stream_discard"
    | "tool_call" | "tool_start" | "tool_output" | "tool_result" | "notice" | "event" | "compaction"
    | "replay_start" | "replay_end";
}>;

// Display records requested per replay page.
const REPLAY_PAGE = 120;
// How many messages the end of a replay builds before it measures the page.
const REPLAY_TAIL = 200;
// How far above the view older chunks build, in pixels.
const OLDER_MARGIN_PX = 1500;
const RUNNING_DELAY_MS = 200;

type Call = Notifications["tool_call"];

interface TextItem {
  kind: "assistant" | "thinking";
  text: string;
  node: HTMLElement;
  body: HTMLElement;
  /** The HTML of each rendered Markdown block, and how many nodes it made. */
  blocks: { html: string; count: number }[] | null;
}

interface Aside {
  kind: "notice" | "divider" | "event" | "user";
  node: HTMLElement;
}

interface Tool {
  kind: "tool";
  call: Call;
  state: "pending" | "running" | "done" | "failed";
  group: Group | null;
  time: number;
  startedMs: number | null;
  elapsedMs: number | null;
  childCount: number;
  jobRunning: boolean;
  node: HTMLDetailsElement;
  summary: HTMLElement;
  mark: HTMLElement;
  result: HTMLElement;
  elapsed: HTMLElement;
  count: HTMLElement;
  actions: HTMLElement;
  expanded: HTMLElement;
  output: HTMLElement;
  children: HTMLElement;
  outputText: string;
  /** Whether the body is built. It builds when the tool first opens. */
  built: boolean;
  outputParts: Part[] | null;
}

interface Group {
  kind: "group";
  node: HTMLDetailsElement;
  summary: HTMLElement;
  mark: HTMLElement;
  counts: HTMLElement;
  current: HTMLElement;
  list: HTMLElement;
  calls: Tool[];
  timer: ReturnType<typeof setTimeout> | null;
}

type Item = TextItem | Aside | Tool | Group;

interface Chunk {
  messages: TranscriptMessage[];
  /** The latest time before the chunk, for the dividers between prompts. */
  latest: number;
}

let view: HTMLElement;
let jump: HTMLButtonElement;

let items: Item[] = [];
let tools = new Map<string, Tool>();
let open: TextItem | null = null;
// Asides that wait for the streaming text above them to end.
let held: Item[] = [];
// The root's calls since the last reply text.
let run: { calls: Tool[]; group: Group | null } | null = null;
let replyTime = 0;
let latest = 0;

let streamRaf = 0;
let streamAssistant: TextItem | null = null;
let streamThinking: TextItem | null = null;
const streamToolOutputs = new Set<Tool>();
let streamFollow = false;
const dirtyGroups = new Set<Group>();
let toolsTimer: ReturnType<typeof setInterval> | null = null;

let scrollRaf = 0;
let unseenBelow = false;
// Whether the transcript keeps its end in view. Scrolling up unpins it, and
// reaching the end pins it again. The code itself only scrolls down.
let pinned = true;
let lastTop = 0;

let replaying = false;
let replayPrepend = false;
let replayCursor: number | null = null;
let loadingOlder = false;
// The transcript messages of a replay in progress, built when it ends.
let replayed: TranscriptMessage[] | null = null;
// Older chunks of the replay that wait to be built, oldest first.
let older: Chunk[] = [];
let olderEdge: HTMLElement | null = null;
// Where `add` puts top-level items, when not the transcript.
let sink: DocumentFragment | null = null;

const blockTemplate = document.createElement("template");

export function attach(transcript: HTMLElement, button: HTMLButtonElement) {
  view = transcript;
  jump = button;
  view.addEventListener("scroll", () => {
    if (scrollRaf) return;
    scrollRaf = requestAnimationFrame(() => {
      scrollRaf = 0;
      if (older.length > 0 || replayCursor !== null) buildOlderNear();
      const top = view.scrollTop;
      if (isAtBottom()) pinned = true;
      else if (top < lastTop) pinned = false;
      lastTop = top;
      updateJumpBottom();
    });
  }, { passive: true });
  // The footer grows with the queue, dialogs and the prompt, which shortens the transcript.
  new ResizeObserver(() => {
    if (pinned) view.scrollTop = view.scrollHeight;
    updateJumpBottom();
  }).observe(view);
}

export function accepts(message: Notification): message is TranscriptMessage {
  return METHODS.has(message.method) || message.method === "replay_start" || message.method === "replay_end";
}

export function handle(message: TranscriptMessage) {
  if (replayed && METHODS.has(message.method)) {
    replayed.push(message);
    return;
  }
  switch (message.method) {
    case "replay_start": replayStart(message.params.prepend); break;
    case "replay_end": replayEnd(message.params.cursor); break;
    case "reply_start": replyTime = message.params.time; seen(replyTime); break;
    case "user_message": user(message.params.text, message.params.time); break;
    case "text_delta": appendDelta("assistant", message.params); break;
    case "thinking_delta": appendDelta("thinking", message.params); break;
    case "stream_discard":
      discard("assistant", message.params.text);
      discard("thinking", message.params.thinking);
      open = null;
      releaseHeld();
      break;
    case "tool_call": toolCall(message.params); break;
    case "tool_start": toolStart(message.params); break;
    case "tool_output": appendOutput(message.params.call_id, message.params.text); break;
    case "tool_result": toolResult(message.params); break;
    case "notice": note(message.params.kind, message.params.text); break;
    case "compaction":
      run = null;
      addAside({ kind: "divider", node: el("div", "divider", formatCompaction(message.params)) });
      break;
    case "event": event(message.params); break;
  }
}

export function clear() {
  resetStreamFlush();
  dirtyGroups.clear();
  if (scrollRaf) {
    cancelAnimationFrame(scrollRaf);
    scrollRaf = 0;
  }
  for (const item of items) if (item.kind === "group" && item.timer) clearTimeout(item.timer);
  if (toolsTimer) {
    clearInterval(toolsTimer);
    toolsTimer = null;
  }
  view.replaceChildren();
  view.classList.remove("replaying");
  replayed = null;
  older = [];
  olderEdge = null;
  replayCursor = null;
  replayPrepend = false;
  loadingOlder = false;
  items = [];
  tools = new Map();
  open = null;
  held = [];
  replaying = false;
  run = null;
  replyTime = 0;
  latest = 0;
  unseenBelow = false;
  pinned = true;
  lastTop = 0;
  updateJumpBottom();
}

export function note(kind: string, text: string) {
  addAside({ kind: "notice", node: el("div", `item notice ${kind}`, text) });
}

/** Ends the text in progress, since the run that streamed it ended. */
export function endRun() {
  flushStream();
  open = null;
  releaseHeld();
}

export function prompt(text: string, time: number) {
  user(text, time);
}

export function jumpToBottom() {
  view.scrollTop = view.scrollHeight;
  unseenBelow = false;
  updateJumpBottom();
}

export function hasTool(id: string) {
  return tools.has(id);
}

export function showTool(id: string) {
  const tool = tools.get(id);
  if (!tool) return;
  if (tool.group) tool.group.node.open = true;
  tool.node.open = true;
  tool.node.scrollIntoView({ block: "nearest" });
}

export function setThinking(thinking: string) {
  view.classList.toggle("hide-thinking", thinking === "hidden");
  if (thinking === "hidden") return;
  for (const node of view.querySelectorAll<HTMLDetailsElement>(".thinking")) node.open = thinking === "expanded";
}

export function setTools(display: string) {
  view.classList.toggle("flat", display !== "coalesced");
  for (const node of view.querySelectorAll<HTMLDetailsElement>(".tool")) node.open = display === "expanded";
  for (const node of view.querySelectorAll<HTMLDetailsElement>(".group")) node.open = display !== "coalesced";
}

export function setTimestamps(on: boolean) {
  view.classList.toggle("stamps", on);
}

export function applyJob(job: Job) {
  const tool = tools.get(job.call);
  if (!tool) return;
  if (!job.status) {
    tool.jobRunning = true;
    setMark(tool, "running");
    tool.result.textContent = "background";
  } else {
    tool.jobRunning = false;
    const failed = jobFailed(job);
    setMark(tool, failed ? "failed" : "done");
    tool.result.textContent = jobStatusText(job);
    if (!tool.outputText && job.result?.length) showOutput(tool, job.result);
  }
  renderToolElapsed(tool);
  syncToolsTimer();
  if (tool.group) renderGroup(tool.group);
}

export function appendOutput(call: string, text: string) {
  const tool = tools.get(call);
  if (!tool) return;
  tool.outputText += text;
  if (replaying) {
    tool.output.textContent = tool.outputText;
    return;
  }
  streamToolOutputs.add(tool);
  streamFollow = true;
  scheduleStreamFlush();
}

function jobFailed(job: Job) {
  return job.status === "failed" || job.status === "signal" || (job.status === "exited" && (job.code ?? 0) !== 0);
}

function jobStatusText({ status, code }: Job) {
  switch (status) {
    case "exited": return code === 0 ? "completed" : code != null ? `exit ${code}` : "exited";
    case "signal": return code != null ? `signal ${code}` : "killed";
    default: return status ?? "";
  }
}

function isAtBottom() {
  return view.scrollHeight - view.scrollTop - view.clientHeight < 40;
}

function hideJump() {
  if (!jump.hidden) {
    jump.hidden = true;
    jump.classList.remove("unseen");
  }
}

function updateJumpBottom() {
  const scrollable = view.scrollHeight > view.clientHeight + 4;
  if (!scrollable || isAtBottom()) {
    unseenBelow = false;
    hideJump();
    return;
  }
  const label = unseenBelow ? "↓ New output" : "↓ Jump to bottom";
  if (jump.hidden) jump.hidden = false;
  if (jump.textContent !== label) jump.textContent = label;
  jump.classList.toggle("unseen", unseenBelow);
}

function follow(action: () => void) {
  // The end of a replay scrolls once. Scrolling for each item makes the
  // browser lay out the page each time.
  if (replaying) return action();
  const atEnd = pinned;
  action();
  if (atEnd) view.scrollTop = view.scrollHeight;
  else unseenBelow = true;
  updateJumpBottom();
}

function add<T extends Item>(item: T, parent?: Tool): T {
  follow(() => (parent ? parent.children : sink ?? view).append(item.node));
  if (!parent) items.push(item);
  return item;
}

function resetStreamFlush() {
  if (streamRaf) {
    cancelAnimationFrame(streamRaf);
    streamRaf = 0;
  }
  streamAssistant = null;
  streamThinking = null;
  streamToolOutputs.clear();
  streamFollow = false;
}

function scheduleStreamFlush() {
  if (!streamRaf) streamRaf = requestAnimationFrame(flushStream);
}

function flushStream() {
  if (streamRaf) {
    cancelAnimationFrame(streamRaf);
    streamRaf = 0;
  }
  const assistant = streamAssistant;
  const thinking = streamThinking;
  const shouldFollow = streamFollow;
  streamAssistant = null;
  streamThinking = null;
  streamFollow = false;
  if (!assistant && !thinking && streamToolOutputs.size === 0 && !shouldFollow) return;
  if (assistant) renderAssistant(assistant.body, assistant.text, assistant);
  if (thinking) thinking.body.textContent = thinking.text;
  for (const tool of streamToolOutputs) tool.output.textContent = tool.outputText;
  streamToolOutputs.clear();
  if (!shouldFollow || replaying) return;
  if (pinned) {
    view.scrollTop = view.scrollHeight;
    unseenBelow = false;
    hideJump();
  } else {
    unseenBelow = true;
    updateJumpBottom();
  }
}

function flushDirtyGroups() {
  for (const known of dirtyGroups) renderGroupNow(known);
  dirtyGroups.clear();
}

function replayStart(prepend: boolean) {
  if (!prepend) {
    const notices = items.filter((item) => item.kind === "notice")
      .concat(held.filter((item) => item.kind === "notice"));
    clear();
    held = notices;
    view.classList.add("replaying");
  }
  replayPrepend = prepend;
  replaying = true;
  replayed = [];
}

function replayEnd(cursor: number | null) {
  if (replayPrepend) {
    const pageChunks = replayed ? chunkReplay(replayed) : [];
    replayed = null;
    replaying = false;
    replayPrepend = false;
    loadingOlder = false;
    replayCursor = cursor;
    older = pageChunks.concat(older);
    if (older.length === 0 && replayCursor === null && olderEdge) {
      olderEdge.remove();
      olderEdge = null;
    } else {
      buildOlderNear();
    }
    return;
  }
  replayCursor = cursor;
  if (replayed) endReplay();
  replaying = false;
  releaseHeld();
  view.classList.remove("replaying");
  view.scrollTop = view.scrollHeight;
  pinned = true;
  buildOlderNear();
  for (const job of app.jobs.values()) applyJob(job);
  syncToolsTimer();
  updateJumpBottom();
}

// Splits the messages where the builder's state starts again: at a prompt,
// or at a reply after assistant text and before any call, so that no text
// item or group of calls spans two chunks.
function chunkReplay(messages: TranscriptMessage[]): Chunk[] {
  const chunks: Chunk[] = [];
  let start = 0;
  let latestBefore = 0;
  let latestSeen = 0;
  let afterText = false;
  messages.forEach((message, index) => {
    const prompt = message.method === "user_message";
    if (index > start && (prompt || (message.method === "reply_start" && afterText))) {
      chunks.push({ messages: messages.slice(start, index), latest: latestBefore });
      start = index;
      latestBefore = latestSeen;
    }
    if (message.method === "text_delta" || message.method === "compaction") afterText = true;
    else if (message.method === "tool_call" || prompt) afterText = false;
    const time = messageTime(message);
    if (time > 0) latestSeen = Math.max(latestSeen, time);
  });
  if (start < messages.length) chunks.push({ messages: messages.slice(start), latest: latestBefore });
  return chunks;
}

function messageTime(message: TranscriptMessage) {
  switch (message.method) {
    case "tool_start": return message.params.started_ms;
    case "user_message": case "reply_start": case "tool_result": return message.params.time;
    default: return 0;
  }
}

function endReplay() {
  const chunks = chunkReplay(replayed!);
  replayed = null;
  let first = chunks.length;
  for (let count = 0; first > 0 && count < REPLAY_TAIL;) count += chunks[--first].messages.length;
  older = chunks.slice(0, first);
  if (older.length > 0 || replayCursor !== null) {
    olderEdge = el("div", "older-edge");
    view.append(olderEdge);
  }
  if (first < chunks.length) latest = chunks[first].latest;
  for (const chunk of chunks.slice(first)) for (const message of chunk.messages) handle(message);
  flushDirtyGroups();
}

function buildOlderNear() {
  if (!olderEdge) return;
  const near = () => olderEdge !== null &&
    olderEdge.getBoundingClientRect().top > view.getBoundingClientRect().top - OLDER_MARGIN_PX;
  if (older.length > 0 && near()) buildOlderBatch();
  if (older.length === 0 && replayCursor !== null && !loadingOlder && near()) {
    loadingOlder = true;
    request("replay", { agent: viewed(), before: replayCursor, limit: REPLAY_PAGE }, (_, error) => {
      if (error) loadingOlder = false;
    });
  }
}

function buildOlderBatch() {
  const batch: Chunk[] = [];
  let messageCount = 0;
  while (older.length > 0 && (batch.length === 0 || messageCount < REPLAY_PAGE)) {
    const chunk = older.pop()!;
    batch.push(chunk);
    messageCount += chunk.messages.length;
  }
  // Build oldest to newest inside one fragment, so that all chunks prepend in one layout.
  batch.reverse();
  const saved = { open, run, held, latest, replyTime, items, replaying };
  const fragment = document.createDocumentFragment();
  const built: Item[] = [];
  sink = fragment;
  replaying = true;
  for (const chunk of batch) {
    open = null;
    run = null;
    held = [];
    latest = chunk.latest;
    items = [];
    for (const message of chunk.messages) handle(message);
    built.push(...items);
  }
  flushDirtyGroups();
  sink = null;
  ({ open, run, held, latest, replyTime, items, replaying } = saved);
  items = built.concat(items);

  const height = view.scrollHeight;
  olderEdge!.after(fragment);
  view.scrollTop += view.scrollHeight - height;
  for (const job of app.jobs.values()) applyJob(job);
  if (older.length === 0 && replayCursor === null) {
    olderEdge!.remove();
    olderEdge = null;
  }
}

function releaseHeld() {
  if (held.length === 0) return;
  const waiting = held;
  held = [];
  for (const item of waiting) add(item);
}

function addAside(item: Item) {
  if (app.running && !replaying && open) {
    held.push(item);
    return;
  }
  flushStream();
  open = null;
  add(item);
}

function formatCompaction(done: Compaction) {
  const k = (n: number) => Math.floor((n + 500) / 1000);
  const base = `Compacted from ${k(done.tokens_before)}k to ${k(done.tokens_after)}k tokens`;
  if (done.elapsed_ms == null) return base;
  return `${base} in ${formatElapsed(done.elapsed_ms)}`;
}

function clock(time: number, withDate: boolean) {
  const date = new Date(time);
  const pad = (number: number) => String(number).padStart(2, "0");
  const hours = `${pad(date.getHours())}:${pad(date.getMinutes())}`;
  if (!withDate) return hours;
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${hours}`;
}

function seen(time: number) {
  if (time > 0) latest = Math.max(latest, time);
}

// The time shows at the right edge of the item's first row while timestamps are on.
function stamp(parent: HTMLElement, time: number, before: Node | null = null) {
  if (!(time > 0)) return;
  let node = parent.querySelector(":scope > .stamp");
  if (!node) {
    node = el("time", "stamp");
    parent.insertBefore(node, before);
  }
  node.textContent = clock(time, false);
}

function user(text: string, time: number) {
  flushStream();
  open = null;
  releaseHeld();
  run = null;
  const divider = app.options.divider;
  if (divider > 0 && latest > 0 && time - latest > divider * 1000) {
    const newDay = new Date(latest).toDateString() !== new Date(time).toDateString();
    add({ kind: "divider", node: el("div", "divider", clock(time, newDay)) });
  }
  seen(time);
  const node = el("div", "item user");
  stamp(node, time);
  node.append(text);
  add({ kind: "user", node });
}

function textItem(kind: TextItem["kind"]): TextItem {
  const body = el("div");
  if (kind !== "thinking") {
    const node = el("div", `item ${kind}`);
    stamp(node, replyTime);
    node.append(body);
    return { kind, text: "", node, body, blocks: null };
  }
  const node = el("details", "item thinking");
  node.open = app.options.thinking === "expanded";
  node.append(el("summary", "", "Thinking..."), body);
  return { kind, text: "", node, body, blocks: null };
}

// While text streams, only the Markdown blocks that changed render again.
function renderAssistant(container: HTMLElement, text: string, item: TextItem | null) {
  if (!item || replaying) {
    container.innerHTML = markdown.render(text);
    if (item) item.blocks = null;
    return;
  }
  const blocks = renderMarkdownBlocks(text);
  const prev = item.blocks ?? [];
  let same = 0;
  let keepNodes = 0;
  while (same < prev.length && same < blocks.length && prev[same].html === blocks[same]) {
    keepNodes += prev[same].count;
    same++;
  }
  if (item.blocks && same === prev.length && same === blocks.length) return;
  if (!item.blocks) container.replaceChildren();
  while (container.childNodes.length > keepNodes) container.lastChild!.remove();
  prev.length = same;
  for (const html of blocks.slice(same)) {
    blockTemplate.innerHTML = html;
    const count = blockTemplate.content.childNodes.length;
    container.append(blockTemplate.content);
    prev.push({ html, count });
  }
  item.blocks = prev;
}

function appendDelta(kind: TextItem["kind"], text: string) {
  if (kind === "assistant" || app.options.thinking !== "hidden") run = null;
  if (!open || open.kind !== kind) {
    flushStream();
    releaseHeld();
    open = add(textItem(kind));
  }
  open.text += text;
  if (replaying) {
    if (kind === "assistant") renderAssistant(open.body, open.text, null);
    else open.body.textContent = open.text;
    return;
  }
  if (kind === "assistant") streamAssistant = open;
  else streamThinking = open;
  streamFollow = true;
  scheduleStreamFlush();
}

// The counts are UTF-8 bytes from the end of the newest item of the kind.
function discard(kind: TextItem["kind"], count: number) {
  flushStream();
  for (let index = items.length - 1; index >= 0 && count > 0; index--) {
    const item = items[index];
    if (item.kind !== kind) continue;
    const bytes = encoder.encode(item.text);
    item.text = decoder.decode(bytes.subarray(0, Math.max(0, bytes.length - count)));
    if (kind === "assistant") renderAssistant(item.body, item.text, item);
    else item.body.textContent = item.text;
    return;
  }
}

function event(params: Notifications["event"]) {
  const newline = params.text.indexOf("\n");
  const header = (newline >= 0 ? params.text.slice(0, newline) : params.text).replace(/\r$/, "");
  const bodyText = newline >= 0 ? params.text.slice(newline + 1).replace(/^[\r\n]+/, "") : "";
  const rich = params.body.length > 0;
  if (!rich && bodyText.length === 0) {
    addAside({ kind: "event", node: el("div", "item event", `${params.source}: ${params.text}`) });
    return;
  }
  const details = el("details", "item event");
  const body = el("div", rich ? "body rich" : "body");
  if (rich) body.append(renderBody(params.body));
  else body.textContent = bodyText;
  details.append(el("summary", "", `${params.source}: ${header}`), body);
  addAside({ kind: "event", node: details });
}

function setMark(tool: Tool, state: Tool["state"]) {
  tool.state = state;
  tool.mark.textContent = state === "running" ? "●" : state === "failed" ? "✗" : state === "done" ? "✓" : "○";
  tool.mark.className = `mark ${state}`;
}

function toolCall(call: Call) {
  flushStream();
  open = null;
  releaseHeld();
  const node = el("details", "tool");
  node.open = app.options.tools === "expanded";
  const summary = el("summary");
  const mark = el("span", "mark", "○");
  const result = el("span", "result");
  const elapsed = el("span", "elapsed");
  const count = el("span", "count");
  const actions = el("span", "row");
  summary.append(mark, el("span", "name", call.name), renderBlock(call.summary), result, elapsed, count, actions);
  const body = el("div", "body");
  const expanded = el("pre");
  const output = el("pre", "output");
  const children = el("div", "children");
  body.append(expanded, output, children);
  node.append(summary, body);
  const tool: Tool = {
    kind: "tool", call, state: "pending", group: null, time: 0, startedMs: null, elapsedMs: null, childCount: 0,
    jobRunning: false, node, summary, mark, result, elapsed, count, actions, expanded, output, children,
    outputText: "", built: false, outputParts: null,
  };
  node.addEventListener("toggle", () => {
    if (node.open) buildTool(tool);
  });
  if (node.open) buildTool(tool);
  tools.set(call.id, tool);
  if (call.parent) {
    const parent = tools.get(call.parent);
    if (parent) {
      parent.childCount += 1;
      parent.count.textContent = `${parent.childCount} ${parent.childCount === 1 ? "call" : "calls"}`;
    }
    add(tool, parent);
    return;
  }
  run ??= { calls: [], group: null };
  run.calls.push(tool);
  if (run.calls.length === 2) run.group = group(run.calls[0]);
  if (!run.group) {
    add(tool);
    return;
  }
  const known = run.group;
  tool.group = known;
  known.calls.push(tool);
  follow(() => known.list.append(node));
  renderGroup(known);
}

function buildTool(tool: Tool) {
  if (tool.built) return;
  tool.built = true;
  const { call } = tool;
  tool.expanded.append(call.body.length > 0 ? renderBody(call.body) : renderBlock(call.summary));
  if (tool.outputParts) tool.output.replaceChildren(renderBody(tool.outputParts));
  tool.outputParts = null;
}

function showOutput(tool: Tool, parts: Part[]) {
  if (tool.built) tool.output.replaceChildren(renderBody(parts));
  else tool.outputParts = parts;
}

// The root's calls between two replies show as one row.
function group(first: Tool): Group {
  const node = el("details", "group");
  node.open = app.options.tools !== "coalesced";
  const mark = el("span", "mark");
  const counts = el("span");
  const current = el("span", "current");
  const list = el("div", "calls");
  const summary = el("summary");
  summary.append(mark, counts, current);
  node.append(summary, list);
  first.node.before(node);
  list.append(first.node);
  const known: Group = { kind: "group", node, summary, mark, counts, current, list, calls: [first], timer: null };
  first.group = known;
  items.push(known);
  return known;
}

function renderGroup(known: Group) {
  if (replaying) dirtyGroups.add(known);
  else renderGroupNow(known);
}

function renderGroupNow(known: Group) {
  if (known.timer) {
    clearTimeout(known.timer);
    known.timer = null;
  }
  const counts = new Map<string, number>();
  let failed = 0;
  let running: Tool | null = null;
  let shown: Tool | null = null;
  let nextWait = Infinity;
  const now = Date.now();
  for (const tool of known.calls) {
    counts.set(tool.call.name, (counts.get(tool.call.name) ?? 0) + 1);
    if (tool.state === "failed") failed++;
    if (tool.state !== "running") continue;
    running ??= tool;
    if (tool.time > 0) {
      const left = tool.time + RUNNING_DELAY_MS - now;
      if (left <= 0) shown ??= tool;
      else if (left < nextWait) nextWait = left;
    }
  }
  known.counts.replaceChildren();
  [...counts].forEach(([name, calls], index) => {
    if (index > 0) known.counts.append(", ");
    known.counts.append(el("span", "name", name));
    if (calls > 1) known.counts.append(` ×${calls}`);
  });
  if (failed) known.counts.append(" · ", el("span", "error", `${failed} failed`));
  known.mark.textContent = running ? "●" : failed ? "✗" : "✓";
  known.mark.className = `mark ${running ? "running" : failed ? "failed" : "done"}`;
  stamp(known.summary, known.calls[0].time, known.current);
  known.current.replaceChildren();
  if (shown) {
    known.current.append(el("span", "name", shown.call.name), " ", renderBlock(shown.call.summary));
  } else if (nextWait < Infinity) {
    known.timer = setTimeout(() => {
      known.timer = null;
      renderGroup(known);
    }, nextWait);
  }
}

function toolStart(start: Notifications["tool_start"]) {
  const tool = tools.get(start.call_id);
  if (!tool) return;
  setMark(tool, "running");
  tool.time = start.started_ms;
  tool.startedMs = start.started_ms;
  seen(tool.time);
  stamp(tool.summary, tool.time);
  renderToolElapsed(tool);
  syncToolsTimer();
  if (tool.group) renderGroup(tool.group);
  for (const action of start.actions) tool.actions.append(actionButton(action));
}

function actionButton(action: Available) {
  const button = el("button", "", action.label);
  button.title = action.description || action.name;
  button.onclick = (event) => {
    event.preventDefault();
    request("run_action", { agent: viewed(), name: action.name });
  };
  return button;
}

function toolResult(result: Notifications["tool_result"]) {
  const tool = tools.get(result.call_id);
  if (!tool) return;
  tool.time ||= result.time;
  tool.elapsedMs = result.elapsed_ms ?? null;
  seen(result.time);
  stamp(tool.summary, tool.time);
  tool.actions.replaceChildren();
  if (tool.jobRunning) {
    tool.result.textContent = "background";
    if (!tool.outputText && result.body.length) showOutput(tool, result.body);
    renderToolElapsed(tool);
    syncToolsTimer();
    return;
  }
  setMark(tool, result.is_error ? "failed" : "done");
  if (tool.group) renderGroup(tool.group);
  tool.result.replaceChildren(renderBlock(result.summary));
  renderToolElapsed(tool);
  syncToolsTimer();
  showOutput(tool, result.body);
}

function renderToolElapsed(tool: Tool, now = Date.now()) {
  let text = "";
  if (tool.state === "running" && tool.startedMs != null) text = formatElapsed(now - tool.startedMs);
  else if (tool.call.parent && tool.elapsedMs != null) text = formatElapsedTenths(tool.elapsedMs);
  tool.elapsed.textContent = text && tool.result.textContent ? `· ${text}` : text;
}

function runningTools() {
  return [...tools.values()].filter((tool) => tool.state === "running" && tool.startedMs != null);
}

function tickRunningTools() {
  const now = Date.now();
  const running = runningTools();
  for (const tool of running) renderToolElapsed(tool, now);
  if (running.length === 0 && toolsTimer) {
    clearInterval(toolsTimer);
    toolsTimer = null;
  }
}

function syncToolsTimer() {
  if (replaying) return;
  const any = runningTools().length > 0;
  if (any && !toolsTimer) toolsTimer = setInterval(tickRunningTools, 1000);
  if (!any && toolsTimer) {
    clearInterval(toolsTimer);
    toolsTimer = null;
  }
}
