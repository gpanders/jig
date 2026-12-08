import { test } from "node:test";
import assert from "node:assert/strict";
import { renderSummary } from "../src/lib/summary.ts";

test("a summary renders Markdown lists and code", () => {
  const html = renderSummary("- Adds `Core.spawn` checks\n- Fixes a leak");
  assert.match(html, /<li>Adds <code>Core.spawn<\/code> checks<\/li>/);
});

test("raw HTML in a summary is escaped", () => {
  const html = renderSummary('Text <script>alert(1)</script> and <img src=x onerror="y">');
  assert.doesNotMatch(html, /<script|<img/);
  assert.match(html, /&lt;script&gt;/);
});
