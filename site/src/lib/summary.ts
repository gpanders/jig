import { Lexer, Marked, Parser } from "marked";

const escapeHtml = (text: string) =>
  text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

const marked = new Marked({
  renderer: {
    html: ({ text }) => escapeHtml(text),
  },
});

/** Renders a model summary as HTML. Raw HTML in the summary is shown as text. */
export function renderSummary(markdown: string): string {
  return marked.parse(markdown, { async: false });
}

const parser = new Parser();
const sentences = new Intl.Segmenter("en", { granularity: "sentence" });

function plainText(markdown: string): string {
  return parser.parseInline(Lexer.lexInline(markdown), parser.textRenderer).replace(/\s+/g, " ").trim();
}

export function digestExcerpt(summary: string): string {
  const paragraph = summary.trim().split(/\r?\n\s*\r?\n/, 1)[0];
  return sentences.segment(plainText(paragraph)).containing(0)?.segment.trim() ?? "";
}

export function splitDigest(reply: string): { headline?: string; summary: string } {
  const line = /^Headline:[ \t]*([^\r\n]*)(?:\r?\n|$)/i.exec(reply);
  if (!line) return { summary: reply };
  const summary = reply.slice(line[0].length).trimStart();
  if (!summary) throw new Error("missing digest summary");
  return { headline: plainText(line[1]) || undefined, summary };
}
