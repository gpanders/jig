import type { Block, Code, Part } from "./protocol.ts";

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export function el<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  className = "",
  text?: string,
): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

export function renderBody(parts: Part[] | null | undefined): DocumentFragment {
  const frag = document.createDocumentFragment();
  if (!parts || parts.length === 0) return frag;
  let wrote = false;
  for (const part of parts) {
    const node = renderBundle(part.bundle ?? {});
    if (!node && !part.title) continue;
    if (wrote) frag.append("\n");
    if (part.title) frag.append(el("span", "muted", part.title), "\n");
    if (node) frag.append(node);
    wrote = true;
  }
  return frag;
}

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

function codeLine(node: HTMLElement, change: string | null) {
  const line = el("span", change ? `line ${change}` : "line");
  node.append(line);
  return line;
}

function renderCode(code: Code): HTMLElement | null {
  const lines = code.lines ?? [];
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
    if (line.change) hasChanges = true;
  }
  const width = hasNumbers ? String(maxNum).length : 0;
  const number = (value: number | null | undefined) => value != null ? String(value).padStart(width, " ") : " ".repeat(width);
  const parts: string[] = [];

  if (hasChanges) {
    const oldText = lines.filter((l) => l.change !== "added").map((l) => l.text ?? "").join("\n");
    const newText = lines.filter((l) => l.change !== "removed").map((l) => l.text ?? "").join("\n");
    const oldHtml = highlightLines(oldText, code.language);
    const newHtml = highlightLines(newText, code.language);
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
    node.innerHTML = parts.join("");
    return node;
  }

  const bashPrompt = !hasNumbers && code.language === "bash";
  const allHtml = highlightLines(lines.map((l) => l.text ?? "").join("\n"), code.language);
  lines.forEach((line, index) => {
    if (index > 0) parts.push("\n");
    if (hasNumbers) parts.push(`<span class="muted prefix">${number(line.number)}  </span>`);
    else if (bashPrompt) parts.push(`<span class="muted prefix">${index === 0 ? "$ " : "  "}</span>`);
    const html = allHtml?.[index];
    parts.push(html != null ? `<span>${html}</span>` : escapeHtml(line.text ?? ""));
  });
  node.innerHTML = parts.join("");
  return node;
}

function renderBundle(bundle: Record<string, unknown>): HTMLElement | null {
  const code = bundle["application/vnd.jig.code+json"] as Code | undefined;
  if (code) return renderCode(code);
  const diff = bundle["text/x-diff"];
  if (diff != null) {
    const node = el("span", "block");
    for (const line of String(diff).split("\n")) {
      if (line.startsWith("@@")) codeLine(node, null).append(el("span", "muted", line));
      else if (line.startsWith("-")) codeLine(node, "removed").append(el("span", "removed", line));
      else if (line.startsWith("+")) codeLine(node, "added").append(el("span", "added", line));
      else codeLine(node, null).append(line);
    }
    return node;
  }
  const segments = bundle["application/vnd.jig.segments+json"] as Block | undefined;
  if (segments) return renderBlock(segments);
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
  const plain = bundle["text/plain"];
  if (typeof plain === "string" && plain) return el("span", "block", plain);
  for (const [mime, value] of Object.entries(bundle)) {
    if (mime.startsWith("image/") || typeof value !== "string" || !value) continue;
    return el("span", "block", value);
  }
  return null;
}

/** A block's runs index UTF-8 bytes of its text. */
export function renderBlock(block: Block | null | undefined, className = "block"): HTMLElement {
  const node = el("span", className);
  if (!block || !block.text) return node;
  const ascii = !/[^\x00-\x7f]/.test(block.text);
  const bytes = ascii ? null : encoder.encode(block.text);
  for (const run of block.runs) {
    const text = bytes
      ? decoder.decode(bytes.subarray(run.start, run.start + run.len))
      : block.text.slice(run.start, run.start + run.len);
    const style = run.style;
    const names: string[] = [];
    if (style) {
      if (style.role && style.role !== "normal") names.push(style.role);
      if (style.bold) names.push("bold");
      if (style.italic) names.push("italic");
      if (style.prefix) names.push("prefix");
    }
    node.append(el("span", names.join(" "), text));
  }
  return node;
}

// Raw HTML in replies shows as text, and images stay off so a reply cannot
// load anything from the network.
export const markdown = markdownit({
  html: false,
  linkify: true,
  highlight(code, lang) {
    const lines = highlightLines(code.replace(/\n$/, ""), lang);
    return lines ? `<pre class="block code reply-code">${lines.join("\n")}</pre>` : "";
  },
}).disable("image");

markdown.renderer.rules.link_open = (tokens, index, options, _env, self) => {
  tokens[index].attrSet("target", "_blank");
  tokens[index].attrSet("rel", "noopener noreferrer");
  return self.renderToken(tokens, index, options);
};

/** The HTML of each top-level block of a Markdown text. */
export function renderMarkdownBlocks(text: string): string[] {
  const env = {};
  const tokens = markdown.parse(text, env);
  const blocks: string[] = [];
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
