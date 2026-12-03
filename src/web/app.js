"use strict";

const token = new URLSearchParams(location.search).get("token") ?? "";
const $ = (id) => document.getElementById(id);
const encoder = new TextEncoder();
const decoder = new TextDecoder();

let client = "";
let events = null;
let nextId = 10;
const pending = new Map();

let session = null;
let connectingSession = "";
let sessionTitle = "";
let agents = new Map();
let viewing = null;
let viewingTitle = "";
let agentsOpen = true;
let sessionList = [];
let models = [];
let selection = { model: "", level: null };
let usage = null;
let queued = [];
let available = new Map();
let jobs = new Map();
let jobsTimer = null;
let toolsTimer = null;
let retryState = null;
let retryTimer = null;
let unseenBelow = false;
// Whether the transcript keeps its end in view. Scrolling up unpins it, and
// reaching the end pins it again. The code itself only scrolls down.
let pinned = true;
let lastTop = 0;
let items = [];
let tools = new Map();
let open = null;
let held = [];
let streamRaf = 0;
let streamAssistant = null;
let streamThinking = null;
const streamToolOutputs = new Set();
let streamFollow = false;
const dirtyGroups = new Set();
let scrollRaf = 0;
let lastSendMode = "";
let replaying = false;
let replayPrepend = false;
let replayCursor = null;
let loadingOlder = false;
// The transcript messages of a replay in progress, built when it ends.
let replayed = null;
// Older chunks of the replay that wait to be built, oldest first.
let older = [];
let olderEdge = null;
// Where `add` puts top-level items, when not the transcript.
let sink = null;
let run = null;
let replyTime = 0;
let latest = 0;
let sessionsAll = false;
let sessionsTimer = null;
let runSince = 0;
let statusTimer = null;
let running = false;
let reloading = false;
let restartPending = "";
let attachments = [];
let nextAttachmentId = 1;

const defaults = { thinking: "hidden", tools: "coalesced", divider: 900, timestamps: false };
const choices = {
  thinking: ["hidden", "collapsed", "expanded"],
  tools: ["coalesced", "collapsed", "expanded"],
};
let options = { ...defaults };

const lookChoices = { theme: ["neutral", "warm"], font: ["sans", "serif"], scheme: ["system", "light", "dark"] };
const lookLabels = {
  neutral: "Neutral", warm: "Warm", sans: "Sans", serif: "Serif",
  system: "System", light: "Light", dark: "Dark",
  hidden: "Hidden", collapsed: "Collapsed", expanded: "Expanded", coalesced: "Grouped",
  false: "Hidden", true: "Shown",
};
const look = { theme: "neutral", font: "sans", scheme: "system", sidebar: true, sidebarWidth: 250 };
try {
  const saved = JSON.parse(localStorage.getItem("jig.web.look") ?? "{}");
  for (const name of Object.keys(look)) {
    const fits = name in lookChoices ? lookChoices[name].includes(saved[name]) : typeof saved[name] === typeof look[name];
    if (fits) look[name] = saved[name];
  }
} catch {}
const darkQuery = matchMedia("(prefers-color-scheme: dark)");
const narrowQuery = matchMedia("(max-width: 760px)");
let sidebarOpen = look.sidebar && !narrowQuery.matches;

function readOptions(given) {
  const result = { ...defaults };
  for (const [name, value] of Object.entries(given ?? {})) {
    const fits = name in choices
      ? choices[name].includes(value)
      : typeof value === typeof defaults[name] && !(typeof value === "number" && value < 0);
    if (fits) result[name] = value;
    else note("err", `invalid web option ${name}: ${JSON.stringify(value)}`);
  }
  return result;
}

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function request(method, params, done) {
  const id = nextId++;
  const message = params === undefined ? { id, method } : { id, method, params };
  pending.set(id, { method, done });
  fetch(`/rpc?token=${encodeURIComponent(token)}&client=${client}`, {
    method: "POST",
    body: JSON.stringify(message),
  }).then((response) => {
    if (!response.ok) settle({ id, error: { code: "unsent", message: `HTTP ${response.status}` } });
  });
  return id;
}

function settle(response) {
  const entry = pending.get(response.id);
  if (!entry) return;
  pending.delete(response.id);
  if (response.error) {
    note("err", `${entry.method}: ${response.error.code} ${response.error.message ?? ""}`.trim());
  }
  entry.done?.(response.result, response.error);
}

function renderBody(parts) {
  const frag = document.createDocumentFragment();
  if (!parts || parts.length === 0) return frag;
  let wrote = false;
  for (const part of parts) {
    const bundle = part.bundle || {};
    const node = renderBundle(bundle);
    if (!node && !part.title) continue;
    if (wrote) frag.append("\n");
    if (part.title) {
      frag.append(el("span", "muted", part.title), "\n");
    }
    if (node) frag.append(node);
    wrote = true;
  }
  return frag;
}

const LANGUAGE_ALIASES = {
  sh: "bash", shell: "bash", zsh: "bash", bash: "bash",
  ".bashrc": "bash", ".zshrc": "bash", ".profile": "bash",
  js: "javascript", mjs: "javascript", cjs: "javascript", jsx: "javascript",
  ts: "typescript", mts: "typescript", cts: "typescript", tsx: "typescript",
  py: "python", rb: "ruby", rs: "rust", yml: "yaml", md: "markdown",
  h: "c", hpp: "cpp", cc: "cpp", cxx: "cpp",
  makefile: "makefile", gnumakefile: "makefile", dockerfile: "dockerfile",
  "text/javascript": "javascript", "application/javascript": "javascript",
  "application/x-javascript": "javascript", "application/ecmascript": "javascript",
  "text/typescript": "typescript", "application/typescript": "typescript",
  "application/json": "json", "text/json": "json",
  "text/x-sh": "bash", "application/x-sh": "bash",
  "text/x-shellscript": "bash", "application/x-shellscript": "bash",
  "text/x-lua": "lua", "application/x-lua": "lua",
  "text/x-zig": "zig", "text/x-python": "python", "application/x-python": "python",
  "text/x-ruby": "ruby", "application/x-ruby": "ruby",
  "text/x-rust": "rust", "text/x-go": "go", "text/x-c": "c", "text/x-c++": "cpp",
  "text/yaml": "yaml", "application/yaml": "yaml", "application/x-yaml": "yaml",
  "text/toml": "ini", "application/toml": "ini",
  "text/html": "xml", "text/xml": "xml", "application/xml": "xml",
  "text/css": "css", "text/x-sql": "sql", "application/sql": "sql",
  "text/markdown": "markdown",
};

function resolveLanguage(hint) {
  if (!hint || typeof hljs === "undefined") return null;
  let key = String(hint).trim().toLowerCase();
  const semi = key.indexOf(";");
  if (semi !== -1) key = key.slice(0, semi).trim();
  const name = LANGUAGE_ALIASES[key] || key;
  return hljs.getLanguage(name) ? name : null;
}

const highlightCache = new Map();
const HIGHLIGHT_CACHE_MAX = 256;

// Splits highlight.js HTML into one HTML string per line, closing and reopening
// open <span> tags across line boundaries so multi-line tokens stay colored.
function highlightLines(text, hint) {
  const language = resolveLanguage(hint);
  if (!language || !text) return null;
  const cacheKey = `${language}\0${text}`;
  const cached = highlightCache.get(cacheKey);
  if (cached !== undefined) return cached;
  const html = hljs.highlight(text, { language, ignoreIllegals: true }).value;
  const lines = [];
  const stack = [];
  let current = "";
  const token = /(<\/?span\b[^>]*>|\n)/g;
  let last = 0;
  let match;
  while ((match = token.exec(html)) !== null) {
    current += html.slice(last, match.index);
    const part = match[1];
    if (part === "\n") {
      for (let i = stack.length - 1; i >= 0; i--) current += "</span>";
      lines.push(current);
      current = stack.join("");
    } else if (part === "</span>") {
      stack.pop();
      current += part;
    } else {
      stack.push(part);
      current += part;
    }
    last = token.lastIndex;
  }
  current += html.slice(last);
  for (let i = stack.length - 1; i >= 0; i--) current += "</span>";
  lines.push(current);
  if (highlightCache.size >= HIGHLIGHT_CACHE_MAX) {
    highlightCache.delete(highlightCache.keys().next().value);
  }
  highlightCache.set(cacheKey, lines);
  return lines;
}

const HTML_ESCAPES = { "&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;", "'": "&#39;" };
function escapeHtml(text) {
  return String(text).replace(/[&<>"']/g, (ch) => HTML_ESCAPES[ch]);
}

function codeLine(node, change) {
  const line = el("span", change ? `line ${change}` : "line");
  node.append(line);
  return line;
}

function renderCode(code) {
  const lines = code.lines || [];
  if (lines.length === 0) return null;
  const node = el("span", "block");
  let maxNum = 0;
  let hasNumbers = false;
  let hasChanges = false;
  for (const line of lines) {
    if (line.number != null) {
      hasNumbers = true;
      if (line.number > maxNum) maxNum = line.number;
    }
    if (line.change === "added" || line.change === "removed") hasChanges = true;
  }
  const width = hasNumbers ? String(maxNum).length : 0;
  const bashPrompt = !hasNumbers && !hasChanges && code.language === "bash";

  if (hasChanges) {
    const oldText = lines.filter((l) => l.change !== "added").map((l) => l.text || "").join("\n");
    const newText = lines.filter((l) => l.change !== "removed").map((l) => l.text || "").join("\n");
    const oldHtml = highlightLines(oldText, code.language);
    const newHtml = highlightLines(newText, code.language);
    let oldIdx = 0;
    let newIdx = 0;
    const parts = [];
    for (const line of lines) {
      const change = line.change === "added" || line.change === "removed" ? line.change : null;
      parts.push(change ? `<span class="line ${change}">` : '<span class="line">');
      if (hasNumbers) {
        const num = line.number != null ? String(line.number).padStart(width, " ") : " ".repeat(width);
        parts.push(`<span class="muted prefix">${num} </span>`);
      }
      const sign = change === "added" ? "+ " : change === "removed" ? "- " : "  ";
      parts.push(`<span class="${change ? `${change} ` : ""}prefix">${sign}</span>`);
      let html = null;
      if (change === "removed") {
        html = oldHtml ? oldHtml[oldIdx] : null;
        oldIdx += 1;
      } else if (change === "added") {
        html = newHtml ? newHtml[newIdx] : null;
        newIdx += 1;
      } else {
        html = newHtml ? newHtml[newIdx] : (oldHtml ? oldHtml[oldIdx] : null);
        oldIdx += 1;
        newIdx += 1;
      }
      if (html != null) parts.push(`<span>${html}</span>`);
      else if (change) parts.push(`<span class="${change}">${escapeHtml(line.text || "")}</span>`);
      else parts.push(escapeHtml(line.text || ""));
      parts.push("</span>");
    }
    node.innerHTML = parts.join("");
    return node;
  }

  const allHtml = highlightLines(lines.map((l) => l.text || "").join("\n"), code.language);
  const parts = [];
  for (let idx = 0; idx < lines.length; idx++) {
    const line = lines[idx];
    if (idx > 0) parts.push("\n");
    if (hasNumbers) {
      const num = line.number != null ? String(line.number).padStart(width, " ") : " ".repeat(width);
      parts.push(`<span class="muted prefix">${num}  </span>`);
    } else if (bashPrompt) {
      parts.push(`<span class="muted prefix">${idx === 0 ? "$ " : "  "}</span>`);
    }
    if (allHtml && allHtml[idx] != null) parts.push(`<span>${allHtml[idx]}</span>`);
    else parts.push(escapeHtml(line.text || ""));
  }
  node.innerHTML = parts.join("");
  return node;
}

function renderBundle(bundle) {
  if (bundle["application/vnd.jig.code+json"]) {
    return renderCode(bundle["application/vnd.jig.code+json"]);
  }
  if (bundle["text/x-diff"] != null) {
    const node = el("span", "block");
    const lines = String(bundle["text/x-diff"]).split("\n");
    for (const line of lines) {
      if (line.startsWith("@@")) codeLine(node, null).append(el("span", "muted", line));
      else if (line.startsWith("-")) codeLine(node, "removed").append(el("span", "removed", line));
      else if (line.startsWith("+")) codeLine(node, "added").append(el("span", "added", line));
      else codeLine(node, null).append(line);
    }
    return node;
  }
  if (bundle["application/vnd.jig.segments+json"]) {
    return renderBlock(bundle["application/vnd.jig.segments+json"]);
  }
  for (const [mime, value] of Object.entries(bundle)) {
    if (mime.startsWith("image/") && typeof value === "string") {
      const img = el("img", "tool-image");
      img.src = `data:${mime};base64,${value}`;
      if (typeof bundle["text/plain"] === "string") img.alt = bundle["text/plain"];
      return img;
    }
  }
  for (const [mime, value] of Object.entries(bundle)) {
    if (mime === "text/plain" || typeof value !== "string") continue;
    const html = highlightLines(value, mime);
    if (html) {
      const node = el("span", "block");
      node.innerHTML = html.map((line) => `<span>${line}</span>`).join("\n");
      return node;
    }
  }
  if (bundle["text/plain"]) {
    const node = el("span", "block");
    node.textContent = bundle["text/plain"];
    return node;
  }
  for (const [mime, value] of Object.entries(bundle)) {
    if (mime.startsWith("image/") || typeof value !== "string" || !value) continue;
    const node = el("span", "block");
    node.textContent = value;
    return node;
  }
  return null;
}

// A block's runs index UTF-8 bytes of its text.
function renderBlock(block, className = "block") {
  const node = el("span", className);
  if (!block || !block.text) return node;
  const ascii = !/[^\x00-\x7f]/.test(block.text);
  const bytes = ascii ? null : encoder.encode(block.text);
  for (const run of block.runs) {
    const text = ascii
      ? block.text.slice(run.start, run.start + run.len)
      : decoder.decode(bytes.subarray(run.start, run.start + run.len));
    const style = run.style;
    let cls = "";
    if (style) {
      if (style.role && style.role !== "normal") cls = style.role;
      if (style.bold) cls = cls ? `${cls} bold` : "bold";
      if (style.italic) cls = cls ? `${cls} italic` : "italic";
      if (style.prefix) cls = cls ? `${cls} prefix` : "prefix";
    }
    const span = el("span", cls);
    span.textContent = text;
    node.append(span);
  }
  return node;
}

function isAtBottom() {
  const view = $("transcript");
  return view.scrollHeight - view.scrollTop - view.clientHeight < 40;
}

function updateJumpBottom() {
  const button = $("jump-bottom");
  if (!button) return;
  const view = $("transcript");
  const scrollable = view.scrollHeight > view.clientHeight + 4;
  if (!scrollable || isAtBottom()) {
    unseenBelow = false;
    if (!button.hidden) {
      button.hidden = true;
      button.classList.remove("unseen");
    }
    return;
  }
  const label = unseenBelow ? "↓ New output" : "↓ Jump to bottom";
  if (button.hidden) button.hidden = false;
  if (button.textContent !== label) button.textContent = label;
  button.classList.toggle("unseen", unseenBelow);
}

function follow(action) {
  // The end of a replay scrolls once. Scrolling for each item makes the
  // browser lay out the page each time.
  if (replaying) return action();
  const view = $("transcript");
  const atEnd = pinned;
  action();
  if (atEnd) {
    view.scrollTop = view.scrollHeight;
  } else {
    unseenBelow = true;
  }
  updateJumpBottom();
}

function add(item, parent) {
  follow(() => ((parent ? parent.children : sink ?? $("transcript")).append(item.node)));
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
  if (streamToolOutputs.size > 0) {
    for (const tool of streamToolOutputs) tool.output.textContent = tool.outputText;
    streamToolOutputs.clear();
  }
  if (shouldFollow && !replaying) {
    const view = $("transcript");
    if (pinned) {
      view.scrollTop = view.scrollHeight;
      unseenBelow = false;
      const button = $("jump-bottom");
      if (button && !button.hidden) {
        button.hidden = true;
        button.classList.remove("unseen");
      }
    } else {
      unseenBelow = true;
      updateJumpBottom();
    }
  }
}

function flushDirtyGroups() {
  if (dirtyGroups.size === 0) return;
  for (const known of dirtyGroups) renderGroupNow(known);
  dirtyGroups.clear();
}

function clearTranscript() {
  resetStreamFlush();
  dirtyGroups.clear();
  if (scrollRaf) {
    cancelAnimationFrame(scrollRaf);
    scrollRaf = 0;
  }
  for (const item of items) if (item.timer) clearTimeout(item.timer);
  if (toolsTimer) {
    clearInterval(toolsTimer);
    toolsTimer = null;
  }
  $("transcript").replaceChildren();
  $("transcript").classList.remove("replaying");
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
  queued = [];
  unseenBelow = false;
  pinned = true;
  lastTop = 0;
  updateJumpBottom();
  renderQueue();
}

// The messages that build the transcript. A replay keeps them and builds the
// newest first, so a long session shows without building all of it.
const TRANSCRIPT_METHODS = new Set([
  "user_message", "reply_start", "thinking_delta", "text_delta", "stream_discard",
  "tool_call", "tool_start", "tool_output", "tool_result", "notice", "event", "compaction",
]);
// Display records requested per replay page.
const REPLAY_PAGE = 120;
// How many messages the end of a replay builds before it measures the page.
const REPLAY_TAIL = 200;
// How far above the view older chunks build, in pixels.
const OLDER_MARGIN_PX = 1500;

// Splits the messages where the builder's state starts again: at a prompt,
// or at a reply after assistant text and before any call, so that no text
// item or group of calls spans two chunks. Each chunk records the latest
// time before it, for the dividers between prompts.
function chunkReplay(messages) {
  const chunks = [];
  let start = 0;
  let latestBefore = 0;
  let latestSeen = 0;
  let afterText = false;
  messages.forEach((message, index) => {
    const { method, params } = message;
    const prompt = method === "user_message";
    if (index > start && (prompt || (method === "reply_start" && afterText))) {
      chunks.push({ messages: messages.slice(start, index), latest: latestBefore });
      start = index;
      latestBefore = latestSeen;
    }
    if (method === "text_delta" || method === "compaction") afterText = true;
    else if (method === "tool_call" || prompt) afterText = false;
    const time = method === "tool_start" ? params.started_ms : params?.time;
    if (time > 0) latestSeen = Math.max(latestSeen, time);
  });
  if (start < messages.length) chunks.push({ messages: messages.slice(start), latest: latestBefore });
  return chunks;
}

function endReplay() {
  const chunks = chunkReplay(replayed);
  replayed = null;
  let first = chunks.length;
  for (let count = 0; first > 0 && count < REPLAY_TAIL; ) count += chunks[--first].messages.length;
  older = chunks.slice(0, first);
  if (older.length > 0 || replayCursor !== null) {
    olderEdge = el("div", "older-edge");
    $("transcript").append(olderEdge);
  }
  if (first < chunks.length) latest = chunks[first].latest;
  for (const chunk of chunks.slice(first)) for (const message of chunk.messages) handle(message);
  flushDirtyGroups();
}

function buildOlderNear() {
  if (!olderEdge) return;
  const view = $("transcript");
  const near = () => olderEdge && olderEdge.getBoundingClientRect().top > view.getBoundingClientRect().top - OLDER_MARGIN_PX;
  if (older.length > 0 && near()) buildOlderBatch();
  if (older.length === 0 && replayCursor !== null && !loadingOlder && near()) {
    loadingOlder = true;
    const before = replayCursor;
    request("replay", { agent: viewed(), before, limit: REPLAY_PAGE }, (_, err) => {
      if (err) loadingOlder = false;
    });
  }
}

function buildOlderBatch() {
  const view = $("transcript");
  const batch = [];
  let messageCount = 0;
  while (older.length > 0 && (batch.length === 0 || messageCount < REPLAY_PAGE)) {
    const chunk = older.pop();
    batch.push(chunk);
    messageCount += chunk.messages.length;
  }
  // Build oldest-to-newest inside one DocumentFragment so all chunks prepend in a single layout.
  batch.reverse();
  const saved = { open, run, held, latest, replyTime, items, replaying };
  const fragment = document.createDocumentFragment();
  const built = [];
  sink = fragment;
  replaying = true;
  for (const chunk of batch) {
    open = null;
    run = null;
    held = [];
    latest = chunk.latest;
    items = [];
    for (const message of chunk.messages) handle(message);
    for (const item of items) built.push(item);
  }
  flushDirtyGroups();
  sink = null;
  ({ open, run, held, latest, replyTime, items, replaying } = saved);
  items = built.concat(items);

  const height = view.scrollHeight;
  olderEdge.after(fragment);
  view.scrollTop += view.scrollHeight - height;
  for (const job of jobs.values()) applyJobToTool(job);
  if (older.length === 0 && replayCursor === null) {
    olderEdge.remove();
    olderEdge = null;
  }
}

function releaseHeld() {
  if (held.length === 0) return;
  const queuedAsides = held;
  held = [];
  for (const item of queuedAsides) add(item);
}

function addAside(item) {
  if (running && !replaying && open && (open.kind === "assistant" || open.kind === "thinking")) {
    held.push(item);
    return;
  }
  flushStream();
  open = null;
  add(item);
}

function note(kind, text) {
  addAside({ kind: "notice", node: el("div", `item notice ${kind}`, text) });
}

function formatCompaction(done) {
  const k = (n) => Math.floor((n + 500) / 1000);
  const base = `Compacted from ${k(done.tokens_before)}k to ${k(done.tokens_after)}k tokens`;
  if (done.elapsed_ms == null) return base;
  const s = Math.floor(done.elapsed_ms / 1000);
  const elapsed = s < 60
    ? `${s}s`
    : s < 3600
      ? `${Math.floor(s / 60)}m ${String(s % 60).padStart(2, "0")}s`
      : `${Math.floor(s / 3600)}h ${String(Math.floor((s % 3600) / 60)).padStart(2, "0")}m`;
  return `${base} in ${elapsed}`;
}

function clock(time, withDate) {
  const date = new Date(time);
  const pad = (number) => String(number).padStart(2, "0");
  const hours = `${pad(date.getHours())}:${pad(date.getMinutes())}`;
  if (!withDate) return hours;
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${hours}`;
}

function seen(time) {
  if (time > 0) latest = Math.max(latest, time);
}

// The time shows at the right edge of the item's first row while timestamps are on.
function stamp(parent, time, before = null) {
  if (!(time > 0)) return;
  let node = parent.querySelector(":scope > .stamp");
  if (!node) {
    node = el("time", "stamp");
    parent.insertBefore(node, before);
  }
  node.textContent = clock(time, false);
}

function user(text, time) {
  flushStream();
  open = null;
  releaseHeld();
  run = null;
  if (options.divider > 0 && latest > 0 && time - latest > options.divider * 1000) {
    const newDay = new Date(latest).toDateString() !== new Date(time).toDateString();
    add({ kind: "divider", node: el("div", "divider", clock(time, newDay)) });
  }
  seen(time);
  const node = el("div", "item user");
  stamp(node, time);
  node.append(text);
  add({ kind: "user", node });
}

function textItem(kind) {
  if (kind !== "thinking") {
    const node = el("div", `item ${kind}`);
    const body = el("div");
    stamp(node, replyTime);
    node.append(body);
    return { kind, text: "", node, body };
  }
  const node = el("details", "item thinking");
  node.open = options.thinking === "expanded";
  const body = el("div");
  node.append(el("summary", "", "Thinking..."), body);
  return { kind, text: "", node, body };
}

// Raw HTML in replies shows as text, and images stay off so a reply cannot
// load anything from the network.
const markdown = markdownit({
  html: false,
  linkify: true,
  highlight(code, lang) {
    const lines = highlightLines(code.replace(/\n$/, ""), lang);
    return lines ? `<pre class="block code reply-code">${lines.join("\n")}</pre>` : "";
  },
}).disable("image");
markdown.renderer.rules.link_open = (tokens, index, options, env, self) => {
  tokens[index].attrSet("target", "_blank");
  tokens[index].attrSet("rel", "noopener noreferrer");
  return self.renderToken(tokens, index, options);
};

const blockTemplate = document.createElement("template");

function renderMarkdownBlocks(text) {
  const env = {};
  const tokens = markdown.parse(text, env);
  const blocks = [];
  let depth = 0;
  let start = 0;
  for (let i = 0; i < tokens.length; i++) {
    depth += tokens[i].nesting;
    if (depth === 0) {
      blocks.push(markdown.renderer.render(tokens.slice(start, i + 1), markdown.options, env));
      start = i + 1;
    }
  }
  if (start < tokens.length) {
    blocks.push(markdown.renderer.render(tokens.slice(start), markdown.options, env));
  }
  return blocks;
}

function renderAssistant(container, text, item) {
  if (!item || replaying) {
    container.innerHTML = markdown.render(text);
    if (item) item.blocks = null;
    return;
  }
  const blocks = renderMarkdownBlocks(text);
  const prev = item.blocks;
  if (!prev) {
    container.replaceChildren();
    const next = [];
    for (const html of blocks) {
      blockTemplate.innerHTML = html;
      const count = blockTemplate.content.childNodes.length;
      container.append(blockTemplate.content);
      next.push({ html, count });
    }
    item.blocks = next;
    return;
  }
  let same = 0;
  let keepNodes = 0;
  while (same < prev.length && same < blocks.length && prev[same].html === blocks[same]) {
    keepNodes += prev[same].count;
    same++;
  }
  if (same === prev.length && same === blocks.length) return;
  while (container.childNodes.length > keepNodes) container.lastChild.remove();
  prev.length = same;
  for (let i = same; i < blocks.length; i++) {
    const html = blocks[i];
    blockTemplate.innerHTML = html;
    const count = blockTemplate.content.childNodes.length;
    container.append(blockTemplate.content);
    prev.push({ html, count });
  }
}

function appendDelta(kind, text) {
  if (kind === "assistant" || options.thinking !== "hidden") run = null;
  if (!open || open.kind !== kind) {
    flushStream();
    releaseHeld();
    open = add(textItem(kind));
  }
  open.text += text;
  if (replaying) {
    if (kind === "assistant") renderAssistant(open.body, open.text);
    else open.body.textContent = open.text;
    return;
  }
  if (kind === "assistant") streamAssistant = open;
  else streamThinking = open;
  streamFollow = true;
  scheduleStreamFlush();
}

function segmented(name, values, current, choose) {
  const node = document.querySelector(`[data-setting="${name}"]`);
  node.replaceChildren(...values.map((value) => {
    const button = el("button", value === current ? "on" : "", lookLabels[value] ?? String(value));
    button.type = "button";
    button.onclick = () => choose(value);
    return button;
  }));
}

function applyLook() {
  const root = document.body;
  root.dataset.theme = look.theme;
  root.dataset.font = look.font;
  const dark = look.scheme === "dark" || (look.scheme === "system" && darkQuery.matches);
  root.classList.toggle("dark", dark);
  root.classList.toggle("no-sidebar", !sidebarOpen);
  root.style.setProperty("--sidebar-width", `${look.sidebarWidth}px`);
  localStorage.setItem("jig.web.look", JSON.stringify(look));
  for (const name of Object.keys(lookChoices)) {
    segmented(name, lookChoices[name], look[name], (value) => {
      look[name] = value;
      applyLook();
    });
  }
}

function setThinking(thinking) {
  options.thinking = thinking;
  $("transcript").classList.toggle("hide-thinking", thinking === "hidden");
  segmented("thinking", choices.thinking, thinking, setThinking);
  if (thinking === "hidden") return;
  for (const node of $("transcript").querySelectorAll(".thinking")) node.open = thinking === "expanded";
}

function discard(kind, count) {
  flushStream();
  for (let index = items.length - 1; index >= 0 && count > 0; index--) {
    const item = items[index];
    if (item.kind !== kind) continue;
    const bytes = encoder.encode(item.text);
    const keep = Math.max(0, bytes.length - count);
    item.text = decoder.decode(bytes.subarray(0, keep));
    if (kind === "assistant") renderAssistant(item.body, item.text, item);
    else item.body.textContent = item.text;
    return;
  }
}

function toolCall(call) {
  flushStream();
  open = null;
  releaseHeld();
  const node = el("details", "tool");
  node.open = options.tools === "expanded";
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
  const tool = {
    kind: "tool", call, state: "pending", group: null, time: 0, startedMs: null, elapsedMs: null, childCount: 0,
    node, summary, mark, result, elapsed, count, actions, body, expanded, output, children, outputText: "",
    built: false, outputParts: null,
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
    return add(tool, parent);
  }
  run ??= { calls: [], group: null };
  run.calls.push(tool);
  if (run.calls.length === 2) run.group = group(run.calls[0]);
  if (!run.group) return add(tool);
  tool.group = run.group;
  run.group.calls.push(tool);
  follow(() => run.group.list.append(node));
  renderGroup(run.group);
}

// A tool's body builds when it first opens, since most calls stay closed.
function buildTool(tool) {
  if (tool.built) return;
  tool.built = true;
  const { call } = tool;
  tool.expanded.append(call.body && call.body.length > 0 ? renderBody(call.body) : renderBlock(call.summary));
  if (tool.outputParts) tool.output.replaceChildren(renderBody(tool.outputParts));
  tool.outputParts = null;
}

function showOutput(tool, parts) {
  if (tool.built) tool.output.replaceChildren(renderBody(parts));
  else tool.outputParts = parts;
}

const RUNNING_DELAY_MS = 200;

// The root's calls between two replies show as one row.
function group(first) {
  const node = el("details", "group");
  node.open = options.tools !== "coalesced";
  const mark = el("span", "mark");
  const counts = el("span");
  const current = el("span", "current");
  const list = el("div", "calls");
  const summary = el("summary");
  summary.append(mark, counts, current);
  node.append(summary, list);
  first.node.before(node);
  list.append(first.node);
  const known = { kind: "group", node, summary, mark, counts, current, list, calls: [first], timer: null };
  first.group = known;
  items.push(known);
  return known;
}

function renderGroup(known) {
  if (replaying) {
    dirtyGroups.add(known);
    return;
  }
  renderGroupNow(known);
}

function renderGroupNow(known) {
  if (known.timer) {
    clearTimeout(known.timer);
    known.timer = null;
  }
  const counts = new Map();
  let failed = 0;
  let running = null;
  let shown = null;
  let nextWait = Infinity;
  const now = Date.now();
  for (const tool of known.calls) {
    counts.set(tool.call.name, (counts.get(tool.call.name) ?? 0) + 1);
    if (tool.state === "failed") failed++;
    if (tool.state === "running") {
      running ??= tool;
      if (tool.time > 0) {
        const left = tool.time + RUNNING_DELAY_MS - now;
        if (left <= 0) shown ??= tool;
        else if (left < nextWait) nextWait = left;
      }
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
  if (shown) known.current.append(el("span", "name", shown.call.name), " ", renderBlock(shown.call.summary));
  else if (nextWait < Infinity) {
    known.timer = setTimeout(() => {
      known.timer = null;
      renderGroup(known);
    }, nextWait);
  }
}

function setTimestamps(on) {
  options.timestamps = on;
  $("transcript").classList.toggle("stamps", on);
  segmented("timestamps", [false, true], on, setTimestamps);
}

function setTools(display) {
  options.tools = display;
  $("transcript").classList.toggle("flat", display !== "coalesced");
  segmented("tools", choices.tools, display, setTools);
  for (const node of $("transcript").querySelectorAll(".tool")) node.open = display === "expanded";
  for (const node of $("transcript").querySelectorAll(".group")) node.open = display !== "coalesced";
}

function toolStart(start) {
  const tool = tools.get(start.call_id);
  if (!tool) return;
  tool.mark.textContent = "●";
  tool.mark.className = "mark running";
  tool.state = "running";
  tool.time = start.started_ms;
  tool.startedMs = start.started_ms;
  seen(tool.time);
  stamp(tool.summary, tool.time);
  renderToolElapsed(tool);
  syncToolsTimer();
  if (tool.group) renderGroup(tool.group);
  for (const action of start.actions) {
    const button = el("button", "", action.label);
    button.title = action.description || action.name;
    button.onclick = (event) => {
      event.preventDefault();
      request("run_action", { agent: viewed(), name: action.name });
    };
    tool.actions.append(button);
  }
}

function toolOutput(output) {
  const tool = tools.get(output.call_id);
  if (!tool) return;
  tool.outputText += output.text;
  if (replaying) {
    tool.output.textContent = tool.outputText;
    return;
  }
  streamToolOutputs.add(tool);
  streamFollow = true;
  scheduleStreamFlush();
}

function toolResult(result) {
  const tool = tools.get(result.call_id);
  if (!tool) return;
  tool.time ||= result.time;
  tool.elapsedMs = result.elapsed_ms ?? null;
  seen(result.time);
  stamp(tool.summary, tool.time);
  tool.actions.replaceChildren();
  if (tool.jobRunning) {
    tool.result.textContent = "background";
    if (!tool.outputText && result.body?.length) showOutput(tool, result.body);
    renderToolElapsed(tool);
    syncToolsTimer();
    return;
  }
  tool.mark.textContent = result.is_error ? "✗" : "✓";
  tool.mark.className = `mark ${result.is_error ? "failed" : "done"}`;
  tool.state = result.is_error ? "failed" : "done";
  if (tool.group) renderGroup(tool.group);
  tool.result.replaceChildren(renderBlock(result.summary));
  renderToolElapsed(tool);
  syncToolsTimer();
  showOutput(tool, result.body);
}

function renderToolElapsed(tool, now = Date.now()) {
  if (tool.state === "running" && tool.startedMs != null) {
    const text = formatElapsed(now - tool.startedMs);
    tool.elapsed.textContent = tool.result.textContent ? `· ${text}` : text;
  } else if (tool.call.parent && tool.elapsedMs != null) {
    const text = formatElapsedTenths(tool.elapsedMs);
    tool.elapsed.textContent = tool.result.textContent ? `· ${text}` : text;
  } else {
    tool.elapsed.textContent = "";
  }
}

function tickRunningTools() {
  const now = Date.now();
  let any = false;
  for (const tool of tools.values()) {
    if (tool.state === "running" && tool.startedMs != null) {
      any = true;
      renderToolElapsed(tool, now);
    }
  }
  if (!any && toolsTimer) {
    clearInterval(toolsTimer);
    toolsTimer = null;
  }
}

function syncToolsTimer() {
  if (replaying) return;
  let any = false;
  for (const tool of tools.values()) {
    if (tool.state === "running" && tool.startedMs != null) {
      any = true;
      break;
    }
  }
  if (any && !toolsTimer) toolsTimer = setInterval(tickRunningTools, 1000);
  if (!any && toolsTimer) {
    clearInterval(toolsTimer);
    toolsTimer = null;
  }
}

function shortJobSuffix(id) {
  const slash = id.lastIndexOf("/");
  return slash >= 0 ? id.slice(slash + 1) : id;
}

function formatElapsed(ms) {
  const seconds = Math.max(0, Math.floor(ms / 1000));
  if (seconds < 60) return `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m ${String(seconds % 60).padStart(2, "0")}s`;
  const hours = Math.floor(minutes / 60);
  return `${hours}h ${String(minutes % 60).padStart(2, "0")}m`;
}

function formatElapsedTenths(ms) {
  const tenths = Math.floor((Math.max(0, ms) + 50) / 100);
  if (tenths < 600) return `${Math.floor(tenths / 10)}.${tenths % 10}s`;
  return formatElapsed(Math.floor(tenths / 10) * 1000);
}

function jobStatusText(status, code) {
  switch (status) {
    case "completed": return "completed";
    case "failed": return "failed";
    case "stopped": return "stopped";
    case "exited": return code === 0 ? "completed" : code != null ? `exit ${code}` : "exited";
    case "signal": return code != null ? `signal ${code}` : "killed";
    default: return status;
  }
}

function jobStatusFailed(status, code) {
  return status === "failed" || status === "signal" || (status === "exited" && (code ?? 0) !== 0);
}

function applyJobToTool(job) {
  const tool = tools.get(job.call);
  if (!tool) return;
  if (!job.status) {
    tool.jobRunning = true;
    tool.mark.textContent = "●";
    tool.mark.className = "mark running";
    tool.state = "running";
    tool.result.textContent = "background";
  } else {
    tool.jobRunning = false;
    const failed = jobStatusFailed(job.status, job.code);
    tool.mark.textContent = failed ? "✗" : "✓";
    tool.mark.className = `mark ${failed ? "failed" : "done"}`;
    tool.state = failed ? "failed" : "done";
    tool.result.textContent = jobStatusText(job.status, job.code);
    if (!tool.outputText && job.result?.length) {
      showOutput(tool, job.result);
    }
  }
  renderToolElapsed(tool);
  syncToolsTimer();
  if (tool.group) renderGroup(tool.group);
}

function jobOutput(output) {
  const tool = tools.get(output.call);
  if (!tool) return;
  tool.outputText += output.text;
  if (replaying) {
    tool.output.textContent = tool.outputText;
    return;
  }
  streamToolOutputs.add(tool);
  streamFollow = true;
  scheduleStreamFlush();
}

function clearJobs() {
  jobs.clear();
  if (jobsTimer) {
    clearInterval(jobsTimer);
    jobsTimer = null;
  }
  $("jobs").replaceChildren();
}

function renderJobs() {
  const list = [...jobs.values()].filter((job) => !job.status);
  const now = Date.now();
  const hasRunning = list.length > 0;
  if (hasRunning && !jobsTimer) jobsTimer = setInterval(renderJobs, 1000);
  if (!hasRunning && jobsTimer) {
    clearInterval(jobsTimer);
    jobsTimer = null;
  }
  const nodes = list.map((job) => {
    const row = el("div", "job-row");
    row.append(el("span", "mark running", "●"));
    row.append(el("span", "muted", `#${shortJobSuffix(job.id)}`));
    if (session?.id && job.agent && job.agent !== session.id) {
      row.append(el("span", "muted", `agent ${shortJobSuffix(job.agent)} ·`));
    }
    row.append(el("span", "bold", job.tool));
    const firstLine = (job.summary || "").split("\n")[0];
    if (firstLine && firstLine !== job.tool) row.append(el("span", "summary", firstLine));
    else row.append(el("span", "summary", ""));
    row.append(el("span", "elapsed", formatElapsed(now - job.started_ms)));
    if (tools.has(job.call)) {
      const openBtn = el("button", "", "Open");
      openBtn.onclick = () => {
        const tool = tools.get(job.call);
        if (!tool) return;
        if (tool.group) tool.group.node.open = true;
        tool.node.open = true;
        tool.node.scrollIntoView({ block: "nearest" });
      };
      row.append(openBtn);
    }
    const stopBtn = el("button", "", "Stop");
    stopBtn.onclick = () => request("stop_job", { id: job.id });
    row.append(stopBtn);
    return row;
  });
  $("jobs").replaceChildren(...nodes);
}

function renderQueue() {
  const nodes = queued.map((text) => el("div", "item user queued", text));
  const row = el("div", "queue-actions");
  if (queued.length > 0 && available.has("recall")) {
    const recall = iconButton(pencil, "Move the queued prompts back to the message box");
    recall.onclick = () => request("run_action", { agent: viewed(), name: "recall" });
    row.append(recall);
  }
  if (queued.length > 0 && available.has("send_now")) {
    const now = el("button", "link", "Send now");
    now.title = "Interrupt the current turn and send the queued prompts (Alt+Enter)";
    now.onclick = () => request("run_action", { agent: viewed(), name: "send_now" });
    row.append(now);
  }
  if (row.childElementCount > 0) nodes.push(row);
  $("queue").replaceChildren(...nodes);
}

const pencil = '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" ' +
  'stroke-linejoin="round"><path d="M4 16l1-4 8.5-8.5 3 3L8 15z"/></svg>';

function iconButton(svg, title) {
  const button = el("button", "icon-button");
  button.insertAdjacentHTML("afterbegin", svg);
  button.title = title;
  return button;
}

function cwdBase(cwd) {
  if (!cwd) return "";
  const trimmed = cwd.replace(/\/+$/, "");
  if (!trimmed) return cwd;
  const slash = trimmed.lastIndexOf("/");
  return slash >= 0 ? trimmed.slice(slash + 1) : trimmed;
}

function viewedTitle() {
  if (!viewing) return sessionTitle;
  const agent = viewedAgent();
  if (agent) viewingTitle = agent.title || agent.name;
  return viewingTitle;
}

function renderTitle() {
  const button = $("title");
  const title = viewedTitle();
  button.textContent = title || "Untitled";
  button.classList.toggle("untitled", !title);
  const label = title || cwdBase(session?.cwd ?? "");
  document.title = label ? `${label} · jig` : "jig";
}

function renderHeader() {
  const model = $("model");
  model.replaceChildren(...models.map((choice) => {
    const option = el("option", "", choice.name);
    option.selected = choice.name === selection.model;
    return option;
  }));
  const levels = models.find((choice) => choice.name === selection.model)?.levels ?? [];
  const level = $("level");
  $("level-picker").hidden = levels.length === 0;
  level.replaceChildren(...levels.map((name) => {
    const option = el("option", "", name);
    option.selected = name === selection.level;
    return option;
  }));
  fitSelect(model);
  fitSelect(level);
  $("model-label").textContent = selection.model?.split("/").pop() ?? "";
  $("level-label").textContent = levels.length > 0 ? selection.level ?? "" : "";
  $("cwd").textContent = session?.cwd ?? "";
  $("title").title = session?.id ? `Rename session ${session.id}` : "Rename session";
  renderTitle();
  renderUsage();
}

// A select is as wide as its longest option. Fit it to the chosen one.
function fitSelect(select) {
  const text = select.selectedOptions[0]?.textContent ?? "";
  const style = getComputedStyle(select);
  fitSelect.canvas ??= document.createElement("canvas").getContext("2d");
  fitSelect.canvas.font = `${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
  const padding = parseFloat(style.paddingLeft) + parseFloat(style.paddingRight);
  select.style.width = `${Math.ceil(fitSelect.canvas.measureText(text).width + padding)}px`;
}

function renderUsage() {
  const cost = $("cost");
  const ring = $("context");
  cost.textContent = "";
  ring.toggleAttribute("hidden", true);
  if (!usage) return;
  const { usd, unpriced } = usage.cost;
  if (usd || unpriced) cost.textContent = `$${usd.toFixed(2)}${unpriced ? "+" : ""}`;
  if (!usage.context_window) return;
  const percent = Math.min(100, Math.round(100 * usage.context_tokens / usage.context_window));
  const k = (n) => `${Math.round(n / 1000)}k`;
  ring.toggleAttribute("hidden", false);
  ring.classList.toggle("full", percent >= 80);
  $("context-used").setAttribute("stroke-dasharray", `${percent} 100`);
  $("context-title").textContent =
    `Context: ${percent}% (${k(usage.context_tokens)} of ${k(usage.context_window)} tokens)`;
}

function clearRetry() {
  retryState = null;
  if (retryTimer) {
    clearInterval(retryTimer);
    retryTimer = null;
  }
  const node = $("retry");
  if (node) {
    node.hidden = true;
    node.textContent = "";
  }
}

function formatRetry(retry, nowMs) {
  const label = retry.compaction ? "Retrying compaction" : "Retrying";
  const remaining = retry.next_attempt_ms == null ? 0 : retry.next_attempt_ms - nowMs;
  const head = remaining > 0
    ? `${label} (${retry.attempt}/${retry.max_attempts}) in ${Math.ceil(remaining / 1000)}s`
    : `${label} (${retry.attempt}/${retry.max_attempts})`;
  return retry.reason ? `${head}: ${retry.reason}` : head;
}

function renderRetry() {
  if (!retryState) return clearRetry();
  const node = $("retry");
  if (!node) return;
  const now = Date.now();
  node.textContent = formatRetry(retryState, now);
  node.hidden = false;
  const waiting = retryState.next_attempt_ms != null && retryState.next_attempt_ms > now;
  if (waiting && !retryTimer) retryTimer = setInterval(renderRetry, 250);
  if (!waiting && retryTimer) {
    clearInterval(retryTimer);
    retryTimer = null;
  }
}

function statusLine(text, className) {
  const node = $("status");
  node.className = className;
  node.replaceChildren();
  if (className === "working") node.append(el("span", "spinner"));
  node.append(text);
}

function renderStatus(status) {
  if (!status.run) {
    flushStream();
    open = null;
    releaseHeld();
  }
  retryState = status.retry ?? null;
  renderRetry();
  if (status.run && !running) runSince = Date.now();
  if (!status.run && running) listSessions();
  running = Boolean(status.run);
  if (statusTimer) {
    clearInterval(statusTimer);
    statusTimer = null;
  }
  const since = () => formatElapsed(Date.now() - runSince);
  if (status.blocked) {
    statusLine(`Waiting: ${status.blocked}`, "blocked");
  } else if (status.activity) {
    const { text, progress } = status.activity;
    statusLine(progress == null ? text : `${text} ${progress}%`, "working");
  } else if (status.run) {
    statusLine(`Working · ${since()}`, "working");
    statusTimer = setInterval(() => statusLine(`Working · ${since()}`, "working"), 1000);
  } else {
    statusLine("Ready", "");
  }
  renderSend();
}

function renderSend() {
  const button = $("send");
  const stop = running && !$("prompt").value.trim() && attachments.length === 0;
  const mode = stop ? "stop" : running ? "queue" : "send";
  if (mode === lastSendMode) return;
  lastSendMode = mode;
  button.replaceChildren();
  button.insertAdjacentHTML("afterbegin", stop
    ? '<svg viewBox="0 0 12 12"><rect x="2" y="2" width="8" height="8" rx="1" fill="currentColor"/></svg>'
    : '<svg viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M6 10V2M2.5 5.5 6 2l3.5 3.5"/></svg>');
  button.title = stop ? "Stop the current turn" : running ? "Queue (Enter) or interrupt (Alt+Enter)" : "Send (Enter)";
}

function renderActions(list) {
  available = new Map(list.map((action) => [action.name, action]));
  $("compact").hidden = !available.has("compact");
  renderQueue();
}

function openDialog(dialog) {
  if ($("dialogs").querySelector(`[data-id="${dialog.id}"]`)) return;
  const node = el("div", "dialog");
  node.dataset.id = dialog.id;
  const reply = (answer) => request("dialog_reply", { id: dialog.id, answer });
  const questions = dialog.questions.map((question) => ({
    question,
    chosen: new Set(question.selected ?? []),
    texts: question.options.map((option) => option.input?.value ?? ""),
  }));
  const choices = (state) => [...state.chosen].sort((a, b) => a - b).map((index) => (
    state.question.options[index].input ? { index, text: state.texts[index] } : { index }
  ));
  const isField = (question) => question.options.length === 1 && question.options[0].input;
  const answered = (state) => {
    if (isField(state.question)) return true;
    if (state.chosen.size === 0) return state.question.multiple;
    return [...state.chosen].every((index) => !state.question.options[index].input || state.texts[index]);
  };
  const submit = () => {
    const missing = questions.find((state) => !answered(state));
    if (missing) return missing.focus?.();
    reply({ chosen: questions.map((state) => (isField(state.question) ? [{ index: 0, text: state.texts[0] }] : choices(state))) });
  };
  const instant = questions.length === 1 && !questions[0].question.multiple &&
    !questions[0].question.options.some((option) => option.input);

  for (const [position, state] of questions.entries()) {
    const { question } = state;
    const section = el("div", "question");
    if (question.header) section.append(el("strong", "", question.header));
    if (question.text?.text) section.append(renderBlock(question.text));
    if (isField(question)) {
      const field = el("input");
      field.value = state.texts[0];
      field.placeholder = question.options[0].input.placeholder || question.options[0].label;
      field.oninput = () => { state.texts[0] = field.value; };
      field.onkeydown = (event) => event.key === "Enter" && submit();
      state.focus = () => field.focus();
      section.append(field);
    } else if (instant) {
      const list = el("div", "items");
      const show = (wanted = "") => list.replaceChildren(...question.options.flatMap((option, index) => {
        if (!`${option.label} ${option.detail}`.toLowerCase().includes(wanted)) return [];
        const button = el("button", state.chosen.has(index) ? "bold" : "", option.label);
        if (option.detail) button.append(el("span", "muted", `  ${option.detail}`));
        button.onclick = () => reply({ chosen: [[{ index }]] });
        return [button];
      }));
      if (!question.text?.text) {
        const filter = el("input");
        filter.placeholder = "Filter";
        filter.oninput = () => show(filter.value.toLowerCase());
        section.append(filter);
      }
      show();
      section.append(list);
    } else {
      const list = el("div", "items");
      const name = `dialog-${dialog.id}-${position}`;
      for (const [index, option] of question.options.entries()) {
        const row = el("label", "row");
        const box = el("input");
        box.type = question.multiple ? "checkbox" : "radio";
        box.name = name;
        box.checked = state.chosen.has(index);
        const pick = (on) => {
          if (!question.multiple) state.chosen.clear();
          if (on) state.chosen.add(index); else state.chosen.delete(index);
          box.checked = on;
        };
        box.onchange = () => pick(box.checked);
        row.append(box, el("span", "", option.label));
        if (option.detail) row.append(el("span", "muted", option.detail));
        if (option.input) {
          const field = el("input");
          field.value = state.texts[index];
          field.placeholder = option.input.placeholder;
          field.oninput = () => {
            state.texts[index] = field.value;
            if (field.value) pick(true);
          };
          field.onkeydown = (event) => event.key === "Enter" && submit();
          row.append(field);
        }
        list.append(row);
      }
      state.focus = () => list.querySelector("input")?.focus();
      section.append(list);
    }
    node.append(section);
  }

  const buttons = el("div", "row");
  if (!instant) {
    const ok = el("button", "", "Submit");
    ok.onclick = submit;
    buttons.append(ok);
  }
  const cancel = el("button", "", "Cancel");
  cancel.onclick = () => reply({ cancel: {} });
  buttons.append(cancel);
  node.append(buttons);
  $("dialogs").append(node);
}

function closeDialog(id) {
  $("dialogs").querySelector(`[data-id="${id}"]`)?.remove();
}

function sessionWhen(ms) {
  const date = new Date(ms);
  const now = new Date();
  const minutes = Math.floor((now - date) / 60000);
  if (minutes < 1) return "now";
  if (minutes < 60) return `${minutes}m`;
  if (date.toDateString() === now.toDateString()) return `${Math.floor(minutes / 60)}h`;
  const options = { month: "short", day: "numeric" };
  if (date.getFullYear() !== now.getFullYear()) options.year = "numeric";
  return date.toLocaleDateString(undefined, options);
}

function sessionGroup(ms) {
  const day = new Date(ms).toDateString();
  const today = new Date();
  if (day === today.toDateString()) return "Today";
  today.setDate(today.getDate() - 1);
  if (day === today.toDateString()) return "Yesterday";
  return "Earlier";
}

function agentRows(nodes) {
  const children = new Map();
  for (const agent of agents.values()) {
    if (!agent.parent) continue;
    const parent = rootId(agent.parent);
    if (!children.has(parent)) children.set(parent, []);
    children.get(parent).push(agent);
  }
  const add = (parent, depth) => {
    for (const agent of children.get(parent) ?? []) {
      const button = el("button", agent.id === viewing ? "session agent current" : "session agent");
      button.type = "button";
      button.style.paddingLeft = `${8 + 16 * depth}px`;
      button.title = agent.id;
      const dot = el("span", "live");
      dot.title = "Running";
      const text = el("span", "text");
      text.append(el("span", "name", agent.title || agent.name));
      button.append(dot, text);
      button.onclick = () => {
        view(agent.id);
        if (narrowQuery.matches) showSidebar(false);
      };
      nodes.push(button);
      add(rootId(agent.id), depth + 1);
    }
  };
  add(session.id, 1);
}

function showSessions(list) {
  sessionList = list;
  const nodes = [];
  let heading = null;
  for (const entry of list) {
    const group = sessionGroup(entry.mtime_ms);
    if (group !== heading) {
      heading = group;
      nodes.push(el("div", "session-group", group));
    }
    const current = session?.id && entry.id === session.id;
    const nested = current && [...agents.values()].some((agent) => agent.parent);
    const button = el("button", current && !viewing ? "session current" : "session");
    button.type = "button";
    const live = liveStatus.get(entry.id) ?? (entry.live ? { state: entry.live, activity: entry.activity } : null);
    const dot = el("span", live ? `live ${live.state}` : "live none");
    if (live) dot.title = stateTitles[live.state] ?? live.state;
    const text = el("span", "text");
    text.append(el("span", entry.title || entry.preview ? "name" : "name untitled", entry.title || entry.preview || "Untitled"));
    if (live?.activity) text.append(el("span", live.state === "error" ? "activity error" : "activity", live.activity));
    if (sessionsAll && entry.cwd) text.append(el("span", "where", entry.cwd));
    button.append(dot, text);
    if (nested) {
      const twisty = el("span", agentsOpen ? "twisty open" : "twisty", "›");
      twisty.title = agentsOpen ? "Hide child agents" : "Show child agents";
      twisty.onclick = (event) => {
        event.stopPropagation();
        agentsOpen = !agentsOpen;
        showSessions(sessionList);
      };
      button.append(twisty);
    }
    button.append(el("span", "when", sessionWhen(entry.mtime_ms)));
    button.title = entry.older_core ? `${entry.id} (held by an older jig)` : entry.id;
    button.onclick = () => {
      if (entry.older_core) {
        note("err", "cannot open session: it is held by an older jig");
        return;
      }
      if (current) view(null);
      else openSession(entry.id);
      if (narrowQuery.matches) showSidebar(false);
    };
    nodes.push(button);
    if (nested && agentsOpen) agentRows(nodes);
  }
  $("session-list").replaceChildren(...nodes);
}

const stateTitles = { working: "Working", idle: "Idle", blocked: "Waiting for you", error: "The last run failed" };
let liveStatus = new Map();
let polling = false;

async function pollStatus() {
  if (!sidebarOpen || document.hidden || polling) return;
  polling = true;
  try {
    const response = await fetch(`/status?token=${encodeURIComponent(token)}`).catch(() => null);
    if (!response?.ok) return;
    const next = new Map(Object.entries(await response.json()));
    if (JSON.stringify([...next]) === JSON.stringify([...liveStatus])) return;
    liveStatus = next;
    if (sessionList.some((entry) => !entry.live !== !next.has(entry.id))) listSessions();
    else showSessions(sessionList);
  } finally {
    polling = false;
  }
}

async function listSessions() {
  if (!sidebarOpen) return;
  const params = new URLSearchParams({
    token,
    all: sessionsAll ? "1" : "0",
    cwd: session?.cwd ?? "",
  });
  const response = await fetch(`/sessions?${params}`).catch(() => null);
  if (!response?.ok) return;
  showSessions(await response.json());
}

function handle(message) {
  if (replayed && TRANSCRIPT_METHODS.has(message.method)) {
    replayed.push(message);
    return;
  }
  const params = message.params;
  switch (message.method) {
    case "resync": clearTranscript(); clearJobs(); break;
    case "subscription_end":
      if (viewing && params === viewing) renderView();
      else if (!viewing && rootId(params) === session?.id) {
        clearTranscript();
        subscribe();
      }
      break;
    case "replay_start": {
      const prepend = Boolean(params?.prepend);
      if (!prepend) {
        const notices = items.filter((item) => item.kind === "notice")
          .concat(held.filter((item) => item.kind === "notice"));
        clearTranscript();
        held = notices;
        renderQueue();
        $("transcript").classList.add("replaying");
      }
      replayPrepend = prepend;
      replaying = true;
      replayed = [];
      break;
    }
    case "replay_end": {
      const nextCursor = params?.cursor ?? null;
      if (replayPrepend) {
        const pageChunks = replayed ? chunkReplay(replayed) : [];
        replayed = null;
        replaying = false;
        replayPrepend = false;
        loadingOlder = false;
        replayCursor = nextCursor;
        older = pageChunks.concat(older);
        if (older.length === 0 && replayCursor === null && olderEdge) {
          olderEdge.remove();
          olderEdge = null;
        } else {
          buildOlderNear();
        }
        break;
      }
      replayCursor = nextCursor;
      if (replayed) endReplay();
      replaying = false;
      releaseHeld();
      $("transcript").classList.remove("replaying");
      $("transcript").scrollTop = $("transcript").scrollHeight;
      pinned = true;
      buildOlderNear();
      for (const job of jobs.values()) applyJobToTool(job);
      renderJobs();
      syncToolsTimer();
      updateJumpBottom();
      break;
    }
    case "reply_start": replyTime = params.time; seen(replyTime); break;
    case "user_message": user(params.text, params.time); break;
    case "queued_prompt": queued.push(params); renderQueue(); break;
    case "prompt_start": queued.shift(); user(params.text, params.time); renderQueue(); break;
    case "prompts_returned":
      queued.splice(0, params.count);
      renderQueue();
      if (params.text) $("prompt").value = params.text + ($("prompt").value ? `\n\n${$("prompt").value}` : "");
      fitPrompt();
      break;
    case "text_delta": appendDelta("assistant", params); break;
    case "thinking_delta": appendDelta("thinking", params); break;
    case "stream_discard":
      discard("assistant", params.text);
      discard("thinking", params.thinking);
      open = null;
      releaseHeld();
      break;
    case "tool_call": toolCall(params); break;
    case "tool_start": toolStart(params); break;
    case "tool_output": toolOutput(params); break;
    case "tool_result": toolResult(params); break;
    case "notice": note(params.kind, params.text); break;
    case "compaction":
      run = null;
      addAside({ kind: "divider", node: el("div", "divider", formatCompaction(params)) });
      break;
    case "event": {
      const nl = params.text.indexOf("\n");
      const header = (nl >= 0 ? params.text.slice(0, nl) : params.text).replace(/\r$/, "");
      const bodyText = nl >= 0 ? params.text.slice(nl + 1).replace(/^[\r\n]+/, "") : "";
      const hasRich = Array.isArray(params.body) && params.body.length > 0;
      if (hasRich || bodyText.length > 0) {
        const details = el("details", "item event");
        const bodyEl = el("div", hasRich ? "body rich" : "body");
        if (hasRich) bodyEl.append(renderBody(params.body));
        else bodyEl.textContent = bodyText;
        details.append(el("summary", "", `${params.source}: ${header}`), bodyEl);
        addAside({ kind: "event", node: details });
      } else {
        addAside({ kind: "event", node: el("div", "item event", `${params.source}: ${params.text}`) });
      }
      break;
    }
    case "session": session = { ...session, ...params }; renderHeader(); listSessions(); break;
    case "selection":
      if (rootId(params.agent) !== rootId(viewed())) break;
      selection = params;
      renderHeader();
      break;
    case "models": models = params; renderHeader(); break;
    case "usage": usage = params; renderUsage(); break;
    case "actions": renderActions(params); break;
    case "status": renderStatus(params); break;
    case "dialog_open": openDialog(params); break;
    case "dialog_close": closeDialog(params); break;
    case "restart_pending":
      restartPending = params || "";
      renderRestartPending();
      break;
    case "restarting":
      restartPending = "";
      renderRestartPending();
      reloadProxy();
      break;
    case "agent_start":
    case "agent_update":
      agents.set(params.id, params);
      if (!params.parent) {
        sessionTitle = params.title ?? "";
        listSessions();
      }
      renderView();
      break;
    case "agent_end":
      agents.delete(params);
      renderView();
      break;
    case "job_start":
      jobs.set(params.id, { ...params });
      applyJobToTool(params);
      renderJobs();
      break;
    case "job_end": {
      const job = jobs.get(params.id);
      if (job) {
        job.status = params.status;
        job.code = params.code ?? null;
        job.result = params.result ?? [];
        job.ended_ms = params.ended_ms;
        applyJobToTool(job);
        renderJobs();
      }
      break;
    }
    case "job_remove":
      jobs.delete(params);
      renderJobs();
      break;
    case "job_output":
      jobOutput(params);
      break;
    default: console.warn("unknown message", message);
  }
}

function subscribe() {
  const id = viewed();
  if (!viewing || viewedAgent()) request("subscribe", id);
  request("replay", { agent: id, limit: REPLAY_PAGE });
}

function rootId(id) {
  return id.endsWith("/0") ? id.slice(0, -2) : id;
}

function viewed() {
  return viewing ?? session?.id ?? connectingSession ?? "";
}

function view(id) {
  const next = id && rootId(id) !== session?.id ? id : null;
  if (next === viewing) return;
  request("unsubscribe", viewed());
  viewing = next;
  clearTranscript();
  subscribe();
  renderView();
}

function viewedAgent() {
  return viewing ? agents.get(viewing) : null;
}

function renderView() {
  const agent = viewedAgent();
  const crumb = $("crumb");
  crumb.hidden = !viewing;
  crumb.textContent = sessionTitle || "Untitled";
  $("prompt").placeholder = !viewing || agent ? "Message jig" : "This agent ended";
  renderTitle();
  renderSend();
  showSessions(sessionList);
}

function applyAttach(result) {
  if (!result) return;
  options = readOptions(result.options);
  setThinking(options.thinking);
  setTools(options.tools);
  setTimestamps(options.timestamps);
  session = result.session;
  connectingSession = session.id;
  agents = new Map((result.agents ?? []).map((agent) => [agent.id, agent]));
  if (viewing && !agents.has(viewing)) viewing = null;
  const root = (result.agents ?? []).find((a) => !a.parent);
  sessionTitle = root?.title ?? "";
  models = session.models;
  selection = { model: session.model, level: session.level };
  renderHeader();
  clearJobs();
  for (const job of result.jobs ?? []) jobs.set(job.id, { ...job });
  renderJobs();
  if (result.usage) handle({ method: "usage", params: result.usage });
  for (const dialog of result.dialogs ?? []) handle({ method: "dialog_open", params: dialog });
  renderQueue();
  renderView();
  listSessions();
  if (viewing) {
    request("unsubscribe", session.id);
    subscribe();
  }
}

function sessionInHash() {
  try {
    return decodeURIComponent(location.hash.slice(1));
  } catch {
    return "";
  }
}

async function openSession(id) {
  const response = await fetch(`/open?token=${encodeURIComponent(token)}`, {
    method: "POST",
    body: JSON.stringify(id ? { session: id } : {}),
  }).catch(() => null);
  if (!response?.ok) {
    const reason = response ? (await response.text()).trim() : "the proxy is not reachable";
    note("err", `cannot open session: ${reason}`);
    if (!events && id) openSession("");
    else if (!events) statusLine("Cannot reach the core", "");
    return;
  }
  const opened = (await response.json()).session;
  if (!opened) {
    sessionsAll = true;
    const toggle = $("sessions-all")?.querySelector("input");
    if (toggle) toggle.checked = true;
    showSidebar(true);
    listSessions();
    statusLine("Select a session", "");
    return;
  }
  history.replaceState(null, "", `${location.pathname}${location.search}#${encodeURIComponent(opened)}`);
  connect(opened);
}

async function waitForReload() {
  if (reloading) return;
  reloading = true;
  if (events) {
    events.close();
    events = null;
  }
  statusLine("Reloading…", "working");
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
  statusLine("Reload timed out", "");
}

function reloadProxy() {
  fetch(`/reload?token=${encodeURIComponent(token)}`, { method: "POST" }).catch(() => null);
  waitForReload();
}

function renderRestartPending() {
  const box = $("restart-pending");
  if (!restartPending) {
    box.hidden = true;
    return;
  }
  const text = $("restart-pending-text");
  const button = $("restart-now");
  if (restartPending === "forcing restart") {
    text.textContent = "Restarting now…";
    button.hidden = true;
  } else {
    text.textContent = `Pending restart (${restartPending})`;
    button.hidden = false;
  }
  box.hidden = false;
}

function reloadAll(forceOverride) {
  if (!session || !events) {
    reloadProxy();
    return;
  }
  const force = typeof forceOverride === "boolean" ? forceOverride : Boolean(restartPending);
  request("restart", { force }, (result, err) => {
    if (err && err.code !== "detached") return;
    if (result?.pending) {
      restartPending = result.reason || "safe point";
      renderRestartPending();
      return;
    }
    restartPending = "";
    renderRestartPending();
    reloadProxy();
  });
}

function connect(id, opts) {
  if (events) events.close();
  pending.clear();
  restartPending = "";
  renderRestartPending();
  if (id !== session?.id) viewing = null;
  connectingSession = id;
  let opened = false;
  const params = new URLSearchParams({ token, session: id, bootstrap: "1", limit: String(REPLAY_PAGE) });
  clearTranscript();
  pending.set(1, { method: "attach", done: applyAttach });
  const source = new EventSource(`/events?${params}`);
  events = source;
  source.addEventListener("hello", (event) => {
    const reconnected = opened;
    opened = true;
    client = JSON.parse(event.data).client;
    restartPending = "";
    renderRestartPending();
    for (const [reqId] of pending) {
      if (!reconnected && reqId === 1) continue;
      settle({ id: reqId, error: { code: "detached", message: "reconnected" } });
    }
    $("dialogs").replaceChildren();
    if (reconnected) {
      clearTranscript();
      pending.set(1, { method: "attach", done: applyAttach });
    }
  });
  source.addEventListener("reload", () => {
    waitForReload();
  });
  source.addEventListener("end", () => {
    source.close();
    renderStatus({ idle: {} });
    statusLine("The core ended", "");
  });
  source.onmessage = (event) => {
    const message = JSON.parse(event.data);
    if (message.agent && rootId(message.agent) !== rootId(viewed())) return;
    if ("method" in message) handle(message);
    else settle(message);
  };
  source.onerror = () => {
    if (reloading) return;
    if (!opened && opts?.fallbackToOpen && source.readyState === EventSource.CLOSED) {
      source.close();
      if (events === source) events = null;
      openSession("");
      return;
    }
    if (source.readyState === EventSource.CLOSED) statusLine("Cannot connect to the session", "");
    else statusLine("Reconnecting", "");
  };
}

function fitPrompt() {
  const prompt = $("prompt");
  prompt.style.height = "auto";
  prompt.style.height = `${prompt.scrollHeight}px`;
  renderSend();
}

const DIRECT_IMAGE_TYPES = new Set(["image/png", "image/jpeg", "image/gif", "image/webp"]);
const MAX_IMAGE_BYTES = 5 * 1024 * 1024;
const IMAGE_NAME_RE = /\.(png|jpe?g|gif|webp|tiff?|heic|heif|bmp|avif)$/i;

function isImageFile(file, mime) {
  const kind = (mime || file?.type || "").toLowerCase();
  if (kind.startsWith("image/")) return true;
  if (file?.name && IMAGE_NAME_RE.test(file.name)) return true;
  return false;
}

function imageFilesFromTransfer(transfer) {
  if (!transfer) return [];
  const files = [];
  if (transfer.items) {
    for (const item of transfer.items) {
      if (item.kind !== "file") continue;
      const file = item.getAsFile();
      if (file && isImageFile(file, item.type)) files.push(file);
    }
  }
  if (files.length === 0 && transfer.files) {
    for (const file of transfer.files) {
      if (isImageFile(file, file.type)) files.push(file);
    }
  }
  return files;
}

function canvasToBlob(canvas, type, quality) {
  return new Promise((resolve) => canvas.toBlob(resolve, type, quality));
}

async function prepareImageBlob(file) {
  const kind = (file.type || "").toLowerCase();
  if (DIRECT_IMAGE_TYPES.has(kind) && (file.size ?? 0) <= MAX_IMAGE_BYTES) return file;
  if (typeof createImageBitmap !== "function" || typeof document === "undefined") return file;
  let bitmap;
  try {
    bitmap = await createImageBitmap(file);
  } catch {
    return file;
  }
  try {
    let { width, height } = bitmap;
    const canvas = document.createElement("canvas");
    const ctx = canvas.getContext("2d");
    if (!ctx) return file;
    const render = async (type, quality) => {
      canvas.width = Math.max(1, Math.round(width));
      canvas.height = Math.max(1, Math.round(height));
      ctx.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
      return canvasToBlob(canvas, type, quality);
    };
    const png = await render("image/png");
    if (png && png.size <= MAX_IMAGE_BYTES) return png;
    for (const scale of [1, 0.75, 0.5, 0.35]) {
      width = bitmap.width * scale;
      height = bitmap.height * scale;
      const jpeg = await render("image/jpeg", 0.85);
      if (jpeg && jpeg.size <= MAX_IMAGE_BYTES) return jpeg;
    }
    return file;
  } finally {
    bitmap.close?.();
  }
}

function renderAttachments() {
  const box = $("attachments");
  if (!box) return;
  const nodes = attachments.map((item) => {
    const chip = el("div", `attachment${item.uploading ? " uploading" : ""}${item.error ? " failed" : ""}`);
    if (item.previewUrl) {
      const img = el("img");
      img.src = item.previewUrl;
      img.alt = item.name;
      chip.append(img);
    }
    const label = item.error ? item.error : item.uploading ? `Uploading ${item.name}…` : item.name;
    chip.append(el("span", "label", label));
    const remove = el("button", "remove", "×");
    remove.type = "button";
    remove.title = "Remove image";
    remove.setAttribute("aria-label", `Remove ${item.name}`);
    remove.onclick = () => removeAttachment(item.id);
    chip.append(remove);
    return chip;
  });
  box.replaceChildren(...nodes);
  renderSend();
}

function removeAttachment(id) {
  const index = attachments.findIndex((item) => item.id === id);
  if (index < 0) return;
  const [removed] = attachments.splice(index, 1);
  if (removed.previewUrl && typeof URL !== "undefined" && URL.revokeObjectURL) {
    URL.revokeObjectURL(removed.previewUrl);
  }
  renderAttachments();
}

function clearAttachments() {
  for (const item of attachments) {
    if (item.previewUrl && typeof URL !== "undefined" && URL.revokeObjectURL) {
      URL.revokeObjectURL(item.previewUrl);
    }
  }
  attachments = [];
  renderAttachments();
}

function attachImages(files) {
  const uploads = [];
  for (const file of files) {
    const id = nextAttachmentId++;
    const previewUrl = typeof URL !== "undefined" && URL.createObjectURL && typeof Blob !== "undefined" && file instanceof Blob
      ? URL.createObjectURL(file)
      : "";
    const entry = {
      id,
      name: file.name || "image.png",
      previewUrl,
      path: "",
      error: "",
      uploading: true,
      promise: null,
    };
    entry.promise = (async () => {
      try {
        const payload = await prepareImageBlob(file);
        const response = await fetch(`/upload?token=${encodeURIComponent(token)}`, {
          method: "POST",
          headers: { "Content-Type": payload.type || file.type || "application/octet-stream" },
          body: payload,
        });
        if (!response.ok) {
          entry.error = (await response.text()).trim() || `upload failed (${response.status})`;
        } else {
          const info = await response.json();
          entry.path = info.path || "";
          if (!entry.path) entry.error = "upload returned no path";
        }
      } catch (err) {
        entry.error = err?.message || "upload failed";
      } finally {
        entry.uploading = false;
        renderAttachments();
      }
    })();
    attachments.push(entry);
    uploads.push(entry.promise);
  }
  renderAttachments();
  return Promise.all(uploads);
}

async function send(interrupt) {
  if (attachments.some((item) => item.uploading)) {
    await Promise.all(attachments.map((item) => item.promise));
  }
  const failed = attachments.find((item) => item.error);
  if (failed) {
    note("err", `image upload failed: ${failed.error}`);
    return;
  }
  const text = $("prompt").value;
  const paths = attachments.map((item) => item.path).filter(Boolean);
  if (!text.trim() && paths.length === 0) {
    if (interrupt && queued.length > 0) request("run_action", { agent: viewed(), name: "send_now" });
    return;
  }
  const combined = paths.length > 0
    ? (text.trim() ? `${paths.join("\n")}\n\n${text}` : paths.join("\n"))
    : text;
  const params = { agent: viewed(), text: combined };
  if (interrupt) params.interrupt = true;
  request("submit", params);
  $("prompt").value = "";
  clearAttachments();
  fitPrompt();
}

// An on-screen keyboard has no Shift+Enter, so Enter adds a line and the button sends.
const touchQuery = matchMedia("(pointer: coarse)");

function handlePaste(event) {
  const files = imageFilesFromTransfer(event.clipboardData);
  if (files.length === 0) return;
  event.preventDefault();
  attachImages(files);
}

$("prompt").addEventListener("keydown", (event) => {
  if (event.key !== "Enter" || event.shiftKey || event.isComposing) return;
  if (touchQuery.matches && !event.altKey) return;
  event.preventDefault();
  send(event.altKey);
});
$("prompt").addEventListener("input", fitPrompt);
$("prompt").addEventListener("paste", handlePaste);
document.addEventListener("paste", (event) => {
  const target = event.target;
  if (target === $("prompt")) return;
  if (target && (target.tagName === "INPUT" || target.tagName === "TEXTAREA")) return;
  handlePaste(event);
});
$("attach").onclick = () => $("image-input").click();
$("image-input").onchange = (event) => {
  const files = [...(event.target.files ?? [])];
  if (files.length > 0) attachImages(files);
  event.target.value = "";
};
const composer = document.querySelector(".composer");
if (composer) {
  composer.addEventListener("dragover", (event) => {
    if (event.dataTransfer?.types?.includes("Files")) {
      event.preventDefault();
      composer.classList.add("drop");
    }
  });
  composer.addEventListener("dragleave", () => composer.classList.remove("drop"));
  composer.addEventListener("drop", (event) => {
    composer.classList.remove("drop");
    const files = imageFilesFromTransfer(event.dataTransfer);
    if (files.length === 0) return;
    event.preventDefault();
    attachImages(files);
  });
}
document.addEventListener("dragover", (event) => {
  if (event.dataTransfer?.types?.includes("Files")) event.preventDefault();
});
document.addEventListener("drop", (event) => {
  if (composer?.contains(event.target)) return;
  const files = imageFilesFromTransfer(event.dataTransfer);
  if (files.length === 0) return;
  event.preventDefault();
  attachImages(files);
});
$("send").onclick = () => {
  if (running && !$("prompt").value.trim() && attachments.length === 0) request("interrupt", viewed());
  else send(false);
  $("prompt").focus();
};
$("model").onchange = (event) => request("set_model", { agent: viewed(), model: event.target.value });
$("level").onchange = (event) => request("set_thinking", { agent: viewed(), level: event.target.value });
$("compact").onclick = () => request("run_action", { agent: viewed(), name: "compact" });
$("settings-button").onclick = (event) => {
  event.stopPropagation();
  $("settings").hidden = !$("settings").hidden;
};
document.addEventListener("click", (event) => {
  if (!$("settings").hidden && !$("settings").contains(event.target)) $("settings").hidden = true;
});
document.addEventListener("keydown", (event) => {
  if (event.key === "Escape") $("settings").hidden = true;
});
function showSidebar(on) {
  sidebarOpen = on;
  if (!narrowQuery.matches) look.sidebar = on;
  applyLook();
  if (on) listSessions();
}

$("hide-sidebar").onclick = () => showSidebar(false);
$("sidebar-edge").onpointerdown = (event) => {
  const edge = event.currentTarget;
  edge.setPointerCapture(event.pointerId);
  edge.classList.add("dragging");
  document.body.classList.add("resizing");
  const left = $("sidebar").getBoundingClientRect().left;
  edge.onpointermove = (move) => {
    look.sidebarWidth = Math.round(Math.min(Math.max(move.clientX - left, 180), innerWidth * 0.6));
    document.body.style.setProperty("--sidebar-width", `${look.sidebarWidth}px`);
  };
  edge.onpointerup = edge.onpointercancel = () => {
    edge.onpointermove = edge.onpointerup = edge.onpointercancel = null;
    edge.classList.remove("dragging");
    document.body.classList.remove("resizing");
    applyLook();
  };
};
$("sidebar-edge").ondblclick = () => {
  look.sidebarWidth = 250;
  applyLook();
};
$("new-session").onclick = () => {
  openSession("new");
  if (narrowQuery.matches) showSidebar(false);
};
addEventListener("hashchange", () => {
  const id = sessionInHash();
  if (id && id !== session?.id) openSession(id);
});
$("show-sidebar").onclick = (event) => {
  event.stopPropagation();
  showSidebar(true);
};
document.addEventListener("click", (event) => {
  if (sidebarOpen && narrowQuery.matches && !$("sidebar").contains(event.target)) showSidebar(false);
});
narrowQuery.addEventListener("change", () => showSidebar(look.sidebar && !narrowQuery.matches));
$("sessions-all").querySelector("input").onchange = (event) => {
  sessionsAll = event.target.checked;
  listSessions();
};
darkQuery.addEventListener("change", applyLook);
sessionsTimer = setInterval(listSessions, 30000);
setInterval(pollStatus, 2000);
$("transcript").addEventListener("scroll", () => {
  if (scrollRaf) return;
  scrollRaf = requestAnimationFrame(() => {
    scrollRaf = 0;
    if (older.length > 0 || replayCursor !== null) buildOlderNear();
    const top = $("transcript").scrollTop;
    if (isAtBottom()) pinned = true;
    else if (top < lastTop) pinned = false;
    lastTop = top;
    updateJumpBottom();
  });
}, { passive: true });
// The footer grows with the queue, dialogs and the prompt, which shortens the transcript.
new ResizeObserver(() => {
  const view = $("transcript");
  if (pinned) view.scrollTop = view.scrollHeight;
  updateJumpBottom();
}).observe($("transcript"));

function paletteCommands() {
  const commands = [];
  const add = (label, run, hint = "") => commands.push({ label, run, hint });
  const pick = (label, placeholder, list) => commands.push({ label: `${label}…`, placeholder, list });
  for (const action of available.values()) {
    add(action.label, () => request("run_action", { agent: viewed(), name: action.name }), action.description);
  }
  add("New session", () => openSession("new"));
  if (session) add("Rename session", () => $("title").onclick());
  if (viewing) add("Show the main agent", () => view(null));
  if (sessionList.some((entry) => entry.id !== session?.id)) {
    pick("Open session", "Open a session", () => sessionList.filter((entry) => entry.id !== session?.id).map((entry) => ({
      label: entry.title || entry.preview || "Untitled",
      hint: sessionWhen(entry.mtime_ms),
      run: () => openSession(entry.id),
    })));
  }
  if (models.length > 1) {
    pick("Switch model", "Choose a model", () => models.map((choice) => ({
      label: choice.name,
      hint: choice.name === selection.model ? "current" : "",
      run: () => request("set_model", { agent: viewed(), model: choice.name }),
    })));
  }
  const levels = models.find((choice) => choice.name === selection.model)?.levels ?? [];
  if (levels.length > 1) {
    pick("Thinking level", "Choose a thinking level", () => levels.map((level) => ({
      label: level,
      hint: level === selection.level ? "current" : "",
      run: () => request("set_thinking", { agent: viewed(), level }),
    })));
  }
  add(sidebarOpen ? "Hide sessions" : "Show sessions", () => showSidebar(!sidebarOpen));
  add(options.timestamps ? "Hide timestamps" : "Show timestamps", () => setTimestamps(!options.timestamps));
  add("Jump to bottom", () => $("jump-bottom").onclick());
  add("Settings", () => { $("settings").hidden = false; });
  add("Reload", () => $("restart").onclick());
  return commands;
}

let paletteSource = paletteCommands;
let paletteShown = [];
let paletteIndex = 0;

function renderPalette() {
  const words = $("palette-input").value.toLowerCase().split(/\s+/).filter(Boolean);
  paletteShown = paletteSource().filter((command) => {
    const text = command.label.toLowerCase();
    return words.every((word) => text.includes(word));
  });
  paletteIndex = Math.min(paletteIndex, Math.max(paletteShown.length - 1, 0));
  const list = $("palette-list");
  if (paletteShown.length === 0) {
    list.replaceChildren(el("div", "empty", "No matching commands"));
    return;
  }
  list.replaceChildren(...paletteShown.map((command, index) => {
    const button = el("button", index === paletteIndex ? "on" : "");
    button.type = "button";
    button.setAttribute("role", "option");
    button.append(el("span", "", command.label));
    if (command.hint) button.append(el("span", "hint", command.hint));
    button.onmousemove = () => {
      if (paletteIndex === index) return;
      paletteIndex = index;
      renderPalette();
    };
    button.onclick = (event) => {
      event.stopPropagation();
      runPalette(index);
    };
    return button;
  }));
  list.children[paletteIndex].scrollIntoView({ block: "nearest" });
}

function showPalette(on) {
  $("palette").hidden = !on;
  if (!on) return;
  $("settings").hidden = true;
  openPaletteList(paletteCommands, "Type a command");
  $("palette-input").focus();
}

function openPaletteList(source, placeholder) {
  paletteSource = source;
  $("palette-input").value = "";
  $("palette-input").placeholder = placeholder;
  paletteIndex = 0;
  renderPalette();
}

function runPalette(index) {
  const command = paletteShown[index];
  if (command?.list) {
    openPaletteList(command.list, command.placeholder);
    $("palette-input").focus();
    return;
  }
  showPalette(false);
  $("prompt").focus();
  command?.run();
}

$("palette-button").onclick = (event) => {
  event.stopPropagation();
  showPalette(true);
};
$("palette").onclick = (event) => {
  if (event.target === $("palette")) showPalette(false);
};
$("palette-input").addEventListener("input", () => {
  paletteIndex = 0;
  renderPalette();
});
$("palette-input").addEventListener("keydown", (event) => {
  if (event.isComposing) return;
  const step = { ArrowDown: 1, ArrowUp: -1 }[event.key] ?? (event.ctrlKey ? { n: 1, p: -1 }[event.key] : undefined);
  if (step) {
    event.preventDefault();
    if (paletteShown.length > 0) paletteIndex = (paletteIndex + step + paletteShown.length) % paletteShown.length;
    renderPalette();
  } else if (event.key === "Enter") {
    event.preventDefault();
    runPalette(paletteIndex);
  } else if (event.key === "Escape") {
    event.preventDefault();
    showPalette(false);
    $("prompt").focus();
  }
});
document.addEventListener("keydown", (event) => {
  const mod = event.ctrlKey || event.metaKey;
  const key = event.key.toLowerCase();
  if (mod && !event.altKey && ((key === "k" && !event.shiftKey) || (key === "p" && event.shiftKey))) {
    event.preventDefault();
    showPalette($("palette").hidden);
  }
});
$("jump-bottom").onclick = () => {
  const view = $("transcript");
  view.scrollTop = view.scrollHeight;
  unseenBelow = false;
  updateJumpBottom();
};
function closeTitleInput() {
  $("title-input").hidden = true;
  $("title").hidden = false;
}

$("title").onclick = () => {
  if (!session) return;
  const input = $("title-input");
  $("title").hidden = true;
  input.hidden = false;
  input.value = viewedTitle();
  input.focus();
  input.select();
};
$("title-input").addEventListener("keydown", (event) => {
  if (event.key === "Escape") {
    event.preventDefault();
    closeTitleInput();
  } else if (event.key === "Enter" && !event.isComposing) {
    event.preventDefault();
    const title = $("title-input").value.trim();
    closeTitleInput();
    request("set_title", { agent: viewed(), title });
  }
});
$("title-input").addEventListener("blur", closeTitleInput);

$("crumb").onclick = () => view(null);
$("restart").onclick = () => {
  $("settings").hidden = true;
  reloadAll();
};
$("restart-now").onclick = () => reloadAll(true);

applyLook();
setThinking(options.thinking);
setTools(options.tools);
setTimestamps(options.timestamps);
renderSend();
const initialSession = sessionInHash();
if (initialSession && initialSession !== "new") connect(initialSession, { fallbackToOpen: true });
else openSession(initialSession);
