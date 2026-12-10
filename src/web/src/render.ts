import type { Block, Code } from "./protocol.ts";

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

function escapeHtml(text: string) {
  return text.replace(/[&<>"']/g, (ch) => HTML_ESCAPES[ch]);
}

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

  const bashPrompt = !hasNumbers && language === "bash";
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

function diffHtml(diff: string) {
  return diff.split("\n").map((line) => {
    const text = escapeHtml(line);
    if (line.startsWith("@@")) return `<span class="line"><span class="muted">${text}</span></span>`;
    if (line.startsWith("-")) return `<span class="line removed"><span class="removed">${text}</span></span>`;
    if (line.startsWith("+")) return `<span class="line added"><span class="added">${text}</span></span>`;
    return `<span class="line">${text}</span>`;
  }).join("");
}

export type BundleView =
  | { html: string }
  | { block: Block }
  | { image: string; alt: string }
  | { frame: string; caption: string; kind: "html" | "svg" }
  | { text: string };

/** The representation of a bundle that the UI shows, or null for none. */
export function bundleView(bundle: Record<string, unknown>, interactive = false): BundleView | null {
  const code = bundle["application/vnd.jig.code+json"] as Code | undefined;
  if (code) {
    const html = codeHtml(code);
    return html == null ? null : { html };
  }
  const diff = bundle["text/x-diff"];
  if (diff != null) return { html: diffHtml(String(diff)) };
  const segments = bundle["application/vnd.jig.segments+json"] as Block | undefined;
  if (segments) return { block: segments };
  const plain = typeof bundle["text/plain"] === "string" ? bundle["text/plain"] : "";
  if (interactive) {
    if (typeof bundle["text/html"] === "string") {
      return { frame: bundle["text/html"], caption: plain, kind: "html" };
    }
    if (typeof bundle["image/svg+xml"] === "string") {
      return { frame: bundle["image/svg+xml"], caption: plain, kind: "svg" };
    }
  }
  for (const [mime, value] of Object.entries(bundle)) {
    if (mime === "image/svg+xml" && typeof value === "string") {
      return { image: `data:image/svg+xml;charset=utf-8,${encodeURIComponent(value)}`, alt: plain };
    }
    if (mime.startsWith("image/") && typeof value === "string") return { image: `data:${mime};base64,${value}`, alt: plain };
  }
  for (const [mime, value] of Object.entries(bundle)) {
    if (mime === "text/plain" || typeof value !== "string") continue;
    const html = highlightLines(value, mime);
    if (html) return { html: html.map((line) => `<span>${line}</span>`).join("\n") };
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

/** Wraps an HTML or SVG artifact with theme CSS variables and optional ResizeObserver height reporting. */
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
  const bridge = includeBridge
    ? `<script>(function(){var N=${safeNonce};function send(){var b=document.body;` +
      `var h=b?Math.ceil(Math.max(b.scrollHeight,b.getBoundingClientRect().height)):0;` +
      `parent.postMessage({type:"jig-artifact-height",nonce:N,height:h},"*");}` +
      `window.addEventListener("message",function(e){if(!e.data||e.data.nonce!==N||e.data.type!=="jig-artifact-theme")return;` +
      `var r=document.documentElement;if(!r)return;for(var k in e.data.vars){` +
      `if(k==="color-scheme")r.style.colorScheme=e.data.vars[k];else r.style.setProperty(k,e.data.vars[k]);}});` +
      `window.addEventListener("load",send);` +
      `if(typeof ResizeObserver!=="undefined"&&document.body){var ro=new ResizeObserver(send);ro.observe(document.body);}` +
      `send();})();<` + `/script>`
    : "";
  if (kind === "svg") {
    return `<!doctype html><html><head><meta charset="utf-8">${baseStyle}</head><body>${content}${bridge}</body></html>`;
  }
  const fullDoc = /^\s*(?:<!doctype\b[^>]*>\s*)?<html[\s>]/i.test(content);
  if (fullDoc) {
    let doc = content;
    const headMatch = /^\s*(?:<!doctype\b[^>]*>\s*)?<html\b[^>]*>\s*<head\b[^>]*>/i.exec(doc);
    if (headMatch) {
      const insertAt = headMatch[0].length;
      doc = `${doc.slice(0, insertAt)}${baseStyle}${doc.slice(insertAt)}`;
    } else {
      doc = doc.replace(/^(\s*(?:<!doctype\b[^>]*>\s*)?<html\b[^>]*>)/i, (match) => `${match}<head>${baseStyle}</head>`);
    }
    if (!bridge) return doc;
    return insertBeforeLastTag(doc, "</body>", bridge) ?? insertBeforeLastTag(doc, "</html>", bridge) ?? `${doc}${bridge}`;
  }
  return `<!doctype html><html><head><meta charset="utf-8">${baseStyle}</head><body>${content}${bridge}</body></html>`;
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

function createMarkdown(breaks: boolean): MarkdownIt {
  const md = markdownit({
    html: false,
    linkify: true,
    breaks,
    highlight(code, lang) {
      const lines = highlightLines(code.replace(/\n$/, ""), lang);
      return lines ? `<pre class="block code reply-code">${lines.join("\n")}</pre>` : "";
    },
  }).disable("image");
  md.renderer.rules.link_open = (tokens, index, options, _env, self) => {
    tokens[index].attrSet("target", "_blank");
    tokens[index].attrSet("rel", "noopener noreferrer");
    return self.renderToken(tokens, index, options);
  };
  return md;
}

// Raw HTML in replies shows as text, and images stay off so a reply cannot
// load anything from the network.
export const markdown = createMarkdown(false);
const markdownBreaks = createMarkdown(true);

/** The HTML of each top-level block of a Markdown text. */
export function renderMarkdownBlocks(text: string, breaks = false): string[] {
  const engine = breaks ? markdownBreaks : markdown;
  const env = {};
  const tokens = engine.parse(text, env);
  const blocks: string[] = [];
  let depth = 0;
  let start = 0;
  for (let i = 0; i < tokens.length; i++) {
    depth += tokens[i].nesting;
    if (depth === 0) {
      blocks.push(engine.renderer.render(tokens.slice(start, i + 1), engine.options, env));
      start = i + 1;
    }
  }
  if (start < tokens.length) {
    blocks.push(engine.renderer.render(tokens.slice(start), engine.options, env));
  }
  return blocks;
}
