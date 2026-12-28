import type { Block, File, FileHighlight } from "$protocol";
import "./diagram.ts";
import { Markdown, type Rendered } from "./markdown.ts";

const LANGUAGE_ALIASES: Record<string, string> = {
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

function languageAlias(hint: string): string | null {
  if (!hint) return null;
  let key = hint.trim().toLowerCase();
  const semi = key.indexOf(";");
  if (semi !== -1) key = key.slice(0, semi).trim();
  return LANGUAGE_ALIASES[key] ?? null;
}

function resolveLanguage(hint: string): string | null {
  if (!hint || typeof hljs === "undefined") return null;
  let key = hint.trim().toLowerCase();
  const semi = key.indexOf(";");
  if (semi !== -1) key = key.slice(0, semi).trim();
  const name = LANGUAGE_ALIASES[key] || key;
  return hljs.getLanguage(name) ? name : null;
}

const highlightCache = new Map<string, string[]>();
const HIGHLIGHT_CACHE_MAX = 256;

/**
 * Highlighted HTML for each line of `text`, or null when the language is
 * unknown. A token that spans lines keeps its color on each line.
 */
export function highlightLines(text: string, hint: string): string[] | null {
  const language = resolveLanguage(hint);
  if (!language || !text) return null;
  const cacheKey = `${language}\0${text}`;
  const cached = highlightCache.get(cacheKey);
  if (cached !== undefined) return cached;
  const html = hljs.highlight(text, { language, ignoreIllegals: true }).value;
  const lines: string[] = [];
  const stack: string[] = [];
  let current = "";
  const token = /(<\/?span\b[^>]*>|\n)/g;
  let last = 0;
  let match;
  while ((match = token.exec(html)) !== null) {
    current += html.slice(last, match.index);
    const part = match[1];
    if (part === "\n") {
      current += "</span>".repeat(stack.length);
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
  current += "</span>".repeat(stack.length);
  lines.push(current);
  if (highlightCache.size >= HIGHLIGHT_CACHE_MAX) {
    highlightCache.delete(highlightCache.keys().next().value!);
  }
  highlightCache.set(cacheKey, lines);
  return lines;
}

const HTML_ESCAPES: Record<string, string> = { "&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;", "'": "&#39;" };

export function escapeHtml(text: string) {
  return text.replace(/[&<>"']/g, (ch) => HTML_ESCAPES[ch]);
}

/** Source text to show, with line numbers from `start` or from a diff hunk. */
type Code = {
  language: string;
  start?: number | null;
  diff?: { old_start: number; new_start: number };
  highlights?: FileHighlight[];
  text: string;
};

type CodeLine = { number: number | null; text: string; change: "added" | "removed" | null };

/** Splits the code's text into lines. A final newline ends the last line. */
function codeLines(code: Code): CodeLine[] {
  if (!code.text) return [];
  const raw = code.text.replace(/\n$/, "").split("\n");
  if (code.diff) {
    let oldNumber = code.diff.old_start;
    let newNumber = code.diff.new_start;
    return raw.map((line) => {
      const kind = line[0] ?? " ";
      const change = kind === "-" ? "removed" : kind === "+" ? "added" : null;
      const number = change === "removed" ? oldNumber : newNumber;
      if (kind !== "+") oldNumber += 1;
      if (kind !== "-") newNumber += 1;
      return { number, text: line.slice(1), change };
    });
  }
  const start = code.start;
  return raw.map((line, index) => ({ number: start == null ? null : start + index, text: line, change: null }));
}

function codeHtml(code: Code): string | null {
  const lines = codeLines(code);
  if (lines.length === 0) return null;
  const language = code.language ?? "";
  let maxNum = 0;
  let hasNumbers = false;
  let hasChanges = false;
  for (const line of lines) {
    if (line.number != null) {
      hasNumbers = true;
      if (line.number > maxNum) maxNum = line.number;
    }
    if (line.change) hasChanges = true;
  }
  const width = hasNumbers ? String(maxNum).length : 0;
  const number = (value: number | null | undefined) => value != null ? String(value).padStart(width, " ") : " ".repeat(width);
  const parts: string[] = [];

  if (hasChanges) {
    const oldText = lines.filter((l) => l.change !== "added").map((l) => l.text ?? "").join("\n");
    const newText = lines.filter((l) => l.change !== "removed").map((l) => l.text ?? "").join("\n");
    const oldHtml = highlightLines(oldText, language);
    const newHtml = highlightLines(newText, language);
    let oldIdx = 0;
    let newIdx = 0;
    for (const line of lines) {
      const change = line.change ?? null;
      parts.push(change ? `<span class="line ${change}">` : '<span class="line">');
      if (hasNumbers) parts.push(`<span class="muted prefix">${number(line.number)} </span>`);
      const sign = change === "added" ? "+ " : change === "removed" ? "- " : "  ";
      parts.push(`<span class="${change ? `${change} ` : ""}prefix">${sign}</span>`);
      let html: string | null | undefined;
      if (change === "removed") {
        html = oldHtml?.[oldIdx];
        oldIdx += 1;
      } else if (change === "added") {
        html = newHtml?.[newIdx];
        newIdx += 1;
      } else {
        html = newHtml ? newHtml[newIdx] : oldHtml?.[oldIdx];
        oldIdx += 1;
        newIdx += 1;
      }
      if (html != null) parts.push(`<span>${html}</span>`);
      else if (change) parts.push(`<span class="${change}">${escapeHtml(line.text ?? "")}</span>`);
      else parts.push(escapeHtml(line.text ?? ""));
      parts.push("</span>");
    }
    return parts.join("");
  }

  const bashPrompt = !hasNumbers && (languageAlias(language) ?? resolveLanguage(language)) === "bash";
  const allHtml = highlightLines(lines.map((l) => l.text).join("\n"), language);
  const highlights = code.highlights ?? [];
  const hasHighlights = highlights.length > 0;
  const lineHighlighted = (lineNumber: number | null) =>
    lineNumber != null && highlights.some((h) => lineNumber >= h.start && lineNumber <= (h.end ?? h.start));
  const notesAfter = (lineNumber: number | null) =>
    lineNumber == null
      ? []
      : highlights.filter((h) => (h.end ?? h.start) === lineNumber && h.note && h.note.trim().length > 0);

  lines.forEach((line, index) => {
    const html = allHtml?.[index];
    const body = html != null ? `<span>${html}</span>` : escapeHtml(line.text ?? "");
    const prefix = hasNumbers
      ? `<span class="muted prefix">${number(line.number)}  </span>`
      : bashPrompt
        ? `<span class="muted prefix">${index === 0 ? "$ " : "  "}</span>`
        : "";
    if (hasHighlights) {
      const cls = lineHighlighted(line.number) ? "line highlight" : "line";
      parts.push(`<span class="${cls}">${prefix}${body}</span>`);
      for (const h of notesAfter(line.number)) {
        parts.push(`<span class="code-note">${escapeHtml(h.note!)}</span>`);
      }
    } else {
      if (index > 0) parts.push("\n");
      parts.push(prefix, body);
    }
  });
  return parts.join("");
}

/** The language hint of `path`: its lower-case extension, or its base name without one. */
function pathLanguage(path: string): string {
  const base = path.slice(path.lastIndexOf("/") + 1);
  const dot = base.lastIndexOf(".");
  return (dot > 0 && dot + 1 < base.length ? base.slice(dot + 1) : base).toLowerCase();
}

type Hunk = { header: string; path: string; oldStart: number; newStart: number; lines: string[] };

function diffPath(rest: string, prefix: string): string {
  const tab = rest.indexOf("\t");
  const name = tab === -1 ? rest : rest.slice(0, tab);
  return name.startsWith(prefix) ? name.slice(prefix.length) : name;
}

/** Splits a unified diff into hunks. Each hunk ends after the line counts of its header. */
function parseDiff(diff: string): Hunk[] {
  const hunks: Hunk[] = [];
  let current: Hunk | null = null;
  let path = "";
  let oldPath = "";
  let oldLeft = 0;
  let newLeft = 0;
  for (const raw of diff.split("\n")) {
    const line = raw.replace(/\r$/, "");
    if (oldLeft === 0 && newLeft === 0) {
      const range = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/.exec(line);
      if (range) {
        current = { header: line, path, oldStart: Number(range[1]), newStart: Number(range[3]), lines: [] };
        hunks.push(current);
        oldLeft = range[2] == null ? 1 : Number(range[2]);
        newLeft = range[4] == null ? 1 : Number(range[4]);
        continue;
      }
      if (line.startsWith("--- ")) {
        oldPath = diffPath(line.slice(4), "a/");
        continue;
      }
      if (line.startsWith("+++ ")) {
        const newPath = diffPath(line.slice(4), "b/");
        path = newPath === "/dev/null" ? oldPath : newPath;
        continue;
      }
      if (!current || !/^[ +-]/.test(line)) continue;
    }
    if (!current || line.startsWith("\\")) continue;
    const kind = line[0] ?? " ";
    if (kind !== "+") oldLeft = Math.max(0, oldLeft - 1);
    if (kind !== "-") newLeft = Math.max(0, newLeft - 1);
    current.lines.push(line === "" ? " " : line);
  }
  return hunks;
}

function diffHtml(diff: string, file: File | undefined) {
  const hunks = parseDiff(diff);
  if (hunks.length === 0) return `<span class="line">${escapeHtml(diff)}</span>`;
  const severalFiles = hunks.some((hunk) => hunk.path !== hunks[0].path);
  const parts: string[] = [];
  hunks.forEach((hunk, index) => {
    if (severalFiles && (index === 0 || hunk.path !== hunks[index - 1].path)) {
      parts.push(`<span class="line"><span class="muted">${escapeHtml(hunk.path)}</span></span>`);
    }
    parts.push(`<span class="line"><span class="muted">${escapeHtml(hunk.header)}</span></span>`);
    const path = hunk.path || file?.path || "";
    const html = codeHtml({
      language: path ? pathLanguage(path) : "",
      diff: { old_start: hunk.oldStart, new_start: hunk.newStart },
      text: hunk.lines.join("\n"),
    });
    if (html) parts.push(html);
  });
  return parts.join("");
}

export type PartInput = {
  action: string;
  placeholder?: string;
  label?: string;
  icon?: string;
  value?: string;
  field?: string;
  args?: Record<string, unknown>;
};

export type BundleView =
  | { html: string }
  | { markdown: string }
  | { block: Block }
  | { input: PartInput }
  | { image: string; alt: string }
  | { frame: string; caption: string; kind: "html" | "svg" }
  | { text: string };

/** Parses and validates an `application/vnd.jig.input+json` bundle payload, or returns null. */
export function parsePartInput(raw: unknown): PartInput | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const record = raw as Record<string, unknown>;
  if (typeof record.action !== "string") return null;
  const action = record.action.trim();
  if (!action) return null;
  const result: PartInput = { action };
  if (typeof record.placeholder === "string" && record.placeholder.length > 0) {
    result.placeholder = record.placeholder;
  }
  if (typeof record.label === "string" && record.label.length > 0) {
    result.label = record.label;
  }
  if (typeof record.icon === "string" && record.icon.length > 0) {
    result.icon = record.icon;
  }
  if (typeof record.value === "string") {
    result.value = record.value;
  }
  if (typeof record.field === "string") {
    const field = record.field.trim();
    if (field.length > 0) result.field = field;
  }
  if (record.args && typeof record.args === "object" && !Array.isArray(record.args)) {
    result.args = record.args as Record<string, unknown>;
  }
  return result;
}

export type SurfaceFillNode = {
  key: string;
  foldable: boolean;
  part: {
    layout?: string;
    bundle?: Record<string, unknown>;
    file?: File | null;
  };
  children: SurfaceFillNode[];
};

/**
 * Returns whether a surface can expand a single non-foldable HTML/SVG frame to fill
 * the remaining pane height, optionally alongside one or more compact input bars.
 */
export function isFrameFillSurface(
  nodes: readonly SurfaceFillNode[],
  activeTabOf?: (node: SurfaceFillNode) => SurfaceFillNode | undefined,
): boolean {
  if (nodes.length === 0) return false;
  let frameCount = 0;
  for (const node of nodes) {
    if (node.foldable) return false;
    if (node.part.layout === "tabs" && node.children.length > 0 && activeTabOf) {
      if (Object.keys(node.part.bundle ?? {}).length > 0) return false;
      const active = activeTabOf(node);
      if (!active || active.children.length > 0) return false;
      const view = bundleView(active.part.bundle ?? {}, true, active.part.file);
      if (view != null && "frame" in view) {
        frameCount += 1;
        continue;
      }
      return false;
    }
    if (node.children.length > 0) return false;
    const view = bundleView(node.part.bundle ?? {}, true, node.part.file);
    if (view != null && "frame" in view) {
      frameCount += 1;
    } else if (view != null && "input" in view) {
      continue;
    } else {
      return false;
    }
  }
  return frameCount === 1;
}

/**
 * The representation of a bundle that the UI shows, or null for none.
 * `file` is the file on disk that the bundle shows, if any.
 */
export function bundleView(bundle: Record<string, unknown>, interactive = false, file?: File | null): BundleView | null {
  const diff = bundle["text/x-diff"];
  if (diff != null) return { html: diffHtml(String(diff), file ?? undefined) };
  const plain = typeof bundle["text/plain"] === "string" ? bundle["text/plain"] : "";
  if (interactive) {
    if (typeof bundle["text/html"] === "string") {
      return { frame: bundle["text/html"], caption: plain, kind: "html" };
    }
    if (typeof bundle["image/svg+xml"] === "string") {
      return { frame: bundle["image/svg+xml"], caption: plain, kind: "svg" };
    }
  }
  const segments = bundle["application/vnd.jig.segments+json"] as Block | undefined;
  if (segments) return { block: segments };
  const input = parsePartInput(bundle["application/vnd.jig.input+json"]);
  if (input) return { input };
  for (const [mime, value] of Object.entries(bundle)) {
    if (mime === "image/svg+xml" && typeof value === "string") {
      return { image: `data:image/svg+xml;charset=utf-8,${encodeURIComponent(value)}`, alt: plain };
    }
    if (mime.startsWith("image/") && typeof value === "string") return { image: `data:${mime};base64,${value}`, alt: plain };
  }
  if (!file && typeof bundle["text/markdown"] === "string") {
    return { markdown: bundle["text/markdown"] };
  }
  if (!file && typeof bundle["text/vnd.mermaid"] === "string") {
    return { html: `<jig-diagram><pre class="block code">${escapeHtml(bundle["text/vnd.mermaid"])}</pre></jig-diagram>` };
  }
  for (const [mime, value] of Object.entries(bundle)) {
    if (mime === "text/plain" || typeof value !== "string") continue;
    const lang = languageAlias(mime) ?? resolveLanguage(mime);
    if (!lang) continue;
    const html = codeHtml({ language: lang, start: file?.start, highlights: file?.highlights, text: value });
    if (html) return { html };
  }
  if (file && typeof bundle["text/plain"] === "string") {
    const html = codeHtml({
      language: pathLanguage(file.path),
      start: file.start,
      highlights: file.highlights,
      text: bundle["text/plain"],
    });
    return html == null ? null : { html };
  }
  if (plain) return { text: plain };
  for (const [mime, value] of Object.entries(bundle)) {
    if (!mime.startsWith("image/") && typeof value === "string" && value) return { text: value };
  }
  return null;
}

function escapeAttr(value: string): string {
  return value
    .replace(/&/g, "&amp;")
    .replace(/"/g, "&quot;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}

function insertBeforeLastTag(html: string, closingTag: string, snippet: string): string | null {
  const idx = html.toLowerCase().lastIndexOf(closingTag);
  if (idx < 0) return null;
  return `${html.slice(0, idx)}${snippet}${html.slice(idx)}`;
}

/** Wraps an HTML or SVG artifact with theme CSS variables and optional bridge scripts. */
export function wrapArtifactDocument(
  content: string,
  kind: "html" | "svg",
  nonce: string,
  themeVars: Record<string, string> = {},
  includeBridge = true,
): string {
  const cssVars = Object.entries(themeVars)
    .filter(([k, v]) => (/^--[a-z0-9-]+$/i.test(k) || k === "color-scheme") && v && !/[;<>{}\r\n]|\/\*/.test(v))
    .map(([k, v]) => `${k}:${v};`)
    .join("");
  const baseStyle =
    `<style data-jig-theme>:root{${cssVars}}html,body{margin:0;padding:0;height:auto;background:var(--bg,transparent);` +
    `color:var(--fg,inherit);font-family:var(--sans,system-ui,sans-serif);}` +
    (kind === "svg" ? `body{padding:8px;box-sizing:border-box;}svg{display:block;margin:0 auto;max-width:100%;height:auto;}` : "") +
    `</style>`;
  const safeNonce = JSON.stringify(nonce).replace(/</g, "\\u003c");
  const headBridge = includeBridge
    ? `<script>(function(){var N=${safeNonce};var hasData=false,currentData=undefined,listeners=[],nextId=0,pending={};` +
      `var api={data:undefined,onUpdate:function(fn){if(typeof fn!=="function")return function(){};listeners.push(fn);` +
      `if(hasData){try{fn(currentData);}catch(_){}}return function(){var i=listeners.indexOf(fn);if(i>=0)listeners.splice(i,1);};},` +
      `action:function(name,args){return new Promise(function(resolve,reject){var id=++nextId;pending[id]={resolve:resolve,reject:reject};` +
      `try{parent.postMessage({type:"jig-action",nonce:N,id:id,name:name,args:args},"*");}catch(err){delete pending[id];reject(err);}});}};` +
      `window.jig=api;` +
      `window.addEventListener("message",function(e){var d=e.data;if(!d||d.nonce!==N)return;` +
      `if(d.type==="jig-artifact-theme"){var r=document.documentElement;if(!r)return;for(var k in d.vars){` +
      `if(k==="color-scheme")r.style.colorScheme=d.vars[k];else r.style.setProperty(k,d.vars[k]);}}` +
      `else if(d.type==="jig-surface-update"){hasData=true;currentData=d.data;api.data=currentData;` +
      `var snap=listeners.slice();for(var i=0;i<snap.length;i++){try{snap[i](currentData);}catch(_){}}}` +
      `else if(d.type==="jig-action-result"){var p=pending[d.id];if(!p)return;delete pending[d.id];` +
      `if(d.ok)p.resolve(d.result);else p.reject(new Error(d.error||"action failed"));}});})();<` + `/script>`
    : "";
  const heightBridge = includeBridge
    ? `<script>(function(){var N=${safeNonce};function send(){var b=document.body;` +
      `var h=b?Math.ceil(Math.max(b.scrollHeight,b.getBoundingClientRect().height)):0;` +
      `parent.postMessage({type:"jig-artifact-height",nonce:N,height:h},"*");}` +
      `window.addEventListener("load",send);` +
      `if(typeof ResizeObserver!=="undefined"&&document.body){var ro=new ResizeObserver(send);ro.observe(document.body);}` +
      `send();})();<` + `/script>`
    : "";
  const headInject = `${baseStyle}${headBridge}`;
  if (kind === "svg") {
    return `<!doctype html><html><head><meta charset="utf-8">${headInject}</head><body>${content}${heightBridge}</body></html>`;
  }
  const fullDoc = /^\s*(?:<!doctype\b[^>]*>\s*)?<html[\s>]/i.test(content);
  if (fullDoc) {
    let doc = content;
    const headMatch = /^\s*(?:<!doctype\b[^>]*>\s*)?<html\b[^>]*>\s*<head\b[^>]*>/i.exec(doc);
    if (headMatch) {
      const insertAt = headMatch[0].length;
      doc = `${doc.slice(0, insertAt)}${headInject}${doc.slice(insertAt)}`;
    } else {
      doc = doc.replace(/^(\s*(?:<!doctype\b[^>]*>\s*)?<html\b[^>]*>)/i, (match) => `${match}<head>${headInject}</head>`);
    }
    if (!heightBridge) return doc;
    return insertBeforeLastTag(doc, "</body>", heightBridge) ?? insertBeforeLastTag(doc, "</html>", heightBridge) ?? `${doc}${heightBridge}`;
  }
  return `<!doctype html><html><head><meta charset="utf-8">${headInject}</head><body>${content}${heightBridge}</body></html>`;
}

const THEME_KEYS = [
  "--bg", "--soft", "--fg", "--muted", "--accent", "--line", "--hover", "--error", "--warning", "--hint", "--sans", "--mono",
];

/** The page's theme variables that an artifact can use. */
export function readThemeVars(): Record<string, string> {
  if (typeof document === "undefined" || !document.body) return {};
  const style = getComputedStyle(document.body);
  const vars: Record<string, string> = {};
  for (const key of THEME_KEYS) {
    const value = style.getPropertyValue(key).trim();
    if (value) vars[key] = value;
  }
  const scheme = style.colorScheme?.trim();
  if (scheme) vars["color-scheme"] = scheme;
  return vars;
}

/** The page's role colors, as `#rrggbb`. */
export function readRoleColors(): Record<string, string> {
  const style = getComputedStyle(document.body);
  const colors: Record<string, string> = {};
  for (const role of ["normal", "muted", "accent", "added", "removed", "warning", "error", "hint"]) {
    const color = style.getPropertyValue(role === "normal" ? "--fg" : `--${role}`).trim();
    if (/^#[0-9a-f]{6}$/i.test(color)) colors[role] = color;
  }
  return colors;
}

/**
 * The attributes of an iframe that shows the artifact document `doc`. The
 * document cannot read the page or its address, which holds the token. Pass
 * `src` to `URL.revokeObjectURL` when the iframe is removed.
 */
export function artifactFrame(doc: string) {
  return {
    sandbox: "allow-scripts",
    referrerpolicy: "no-referrer",
    src: URL.createObjectURL(new Blob([doc], { type: "text/html;charset=utf-8" })),
  } as const;
}

/** Wraps an artifact in a static host page with a full-viewport sandboxed iframe for opening in a tab. */
export function wrapStandaloneTabDocument(
  content: string,
  kind: "html" | "svg",
  themeVars: Record<string, string> = {},
  title = "Artifact",
): string {
  const inner = wrapArtifactDocument(content, kind, "", themeVars, false);
  const safeTitle = escapeAttr(title || "Artifact");
  return `<!doctype html><html><head><meta charset="utf-8">` +
    `<title>${safeTitle}</title>` +
    `<style>html,body,iframe{margin:0;padding:0;width:100%;height:100%;border:0;display:block;}</style>` +
    `</head><body><iframe sandbox="allow-scripts" title="${safeTitle}" srcdoc="${escapeAttr(inner)}"></iframe></body></html>`;
}

/** Returns the HTML of a fenced or indented code block. */
function codeBlockHtml(language: string, text: string, closed: boolean): string {
  const lines = highlightLines(text.replace(/\n$/, ""), language);
  const html = lines
    ? `<pre class="block code">${lines.join("\n")}</pre>`
    : `<pre><code>${escapeHtml(text)}</code></pre>`;
  const lang = language.toLowerCase();
  if (convertible.has(lang)) {
    return `<jig-diagram lang="${escapeAttr(lang)}"${closed ? "" : " partial"}>${html}</jig-diagram>`;
  }
  return lang === "mermaid" ? `<jig-diagram>${html}</jig-diagram>` : html;
}

const NO_LANGUAGES: ReadonlySet<string> = new Set();
/** The languages with converters, for the text that is being rendered. */
let convertible = NO_LANGUAGES;

let markdown: Markdown | null = null;

/** Loads the Markdown renderer. Texts show as their source when it cannot load. */
export async function loadMarkdown() {
  try {
    useMarkdown(await WebAssembly.compileStreaming(fetch(new URL("../generated/markdown.wasm", import.meta.url))));
  } catch (error) {
    console.error("cannot load the Markdown renderer", error);
  }
}

/** Renders Markdown with the compiled `markdown.wasm`. */
export function useMarkdown(module: WebAssembly.Module) {
  markdown = new Markdown(module, codeBlockHtml);
}

function renderBlocks(text: string, breaks: boolean, languages: ReadonlySet<string>): Rendered {
  convertible = languages;
  const rendered = markdown?.render(text, breaks);
  return rendered ?? { blocks: [`<pre>${escapeHtml(text)}</pre>`], finishedBlocks: 0, finishedLength: 0, hasDefinitions: false };
}

/**
 * The HTML of each top-level block of a Markdown text. A code block in one of
 * the lowercase `languages` can show a converted form.
 */
export function renderMarkdownBlocks(text: string, breaks = false, languages = NO_LANGUAGES): string[] {
  return renderBlocks(text, breaks, languages).blocks;
}

/**
 * A `renderMarkdownBlocks` for text that grows. A call whose text extends the
 * text of the previous call renders only the end of the text.
 */
export function createBlockRenderer(): typeof renderMarkdownBlocks {
  let finishedLanguages = NO_LANGUAGES;
  let prefix = "";
  let finished: string[] = [];
  let finishedBreaks = false;
  const restart = () => {
    prefix = "";
    finished = [];
  };
  return (text, breaks = false, languages = NO_LANGUAGES) => {
    if (breaks !== finishedBreaks || languages !== finishedLanguages || !text.startsWith(prefix)) restart();
    finishedBreaks = breaks;
    finishedLanguages = languages;
    let rendered = renderBlocks(text.slice(prefix.length), breaks, languages);
    if (rendered.hasDefinitions && prefix) {
      restart();
      rendered = renderBlocks(text, breaks, languages);
    }
    const blocks = finished.concat(rendered.blocks);
    finished = blocks.slice(0, finished.length + rendered.finishedBlocks);
    prefix = text.slice(0, prefix.length + rendered.finishedLength);
    return blocks;
  };
}
