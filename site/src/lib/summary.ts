import { Marked } from "marked";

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
