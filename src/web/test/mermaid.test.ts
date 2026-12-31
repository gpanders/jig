import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

const { Mermaid } = await import("../src/mermaid.ts");
const { bundleView, renderMarkdownBlocks, useMarkdown } = await import("../src/render.ts");
useMarkdown(new WebAssembly.Module(readFileSync(new URL("../generated/markdown.wasm", import.meta.url))));

const wasm = readFileSync(new URL("../generated/mermaid.wasm", import.meta.url));
const mermaid = new Mermaid(new WebAssembly.Module(wasm));
const render = (source: string, cols = 80, measure = (text: string) => text.length) =>
  mermaid.render(source, cols, { width: 8, height: 18 }, measure);

test("each supported type of diagram renders as SVG", () => {
  for (const source of [
    "flowchart LR\n  A[Parse] -->|ok| B[Layout]",
    "stateDiagram-v2\n  [*] --> Parse\n  Parse --> Layout: ok",
    "sequenceDiagram\n  Parse->>Layout: ok",
  ]) {
    const svg = render(source);
    assert.ok(svg?.startsWith("<svg") && svg.endsWith("</svg>"));
    for (const text of ["Parse", "Layout", "ok"]) assert.match(svg, new RegExp(`>${text}<`));
  }
});

test("an unsupported diagram has no SVG", () => {
  assert.equal(render("pie title Pets\n  \"Dogs\" : 10"), null);
  assert.equal(render(""), null);
});

test("an incomplete last line hides a flowchart only when the source is complete", () => {
  const source = "flowchart LR\n  A --> B\n  B --> C[op";
  const draw = (partial: boolean) => mermaid.render(source, 80, { width: 8, height: 18 }, (text) => text.length, partial);
  assert.match(draw(true)!, />A</);
  assert.equal(draw(false), null);
  assert.match(renderMarkdownBlocks(`\`\`\`mermaid\n${source}`)[0], /^<jig-diagram partial>/);
});

test("the text of a diagram cannot add markup", () => {
  const svg = render('flowchart LR\n  A["<img src=x onerror=alert(1)>"] --> B');
  assert.doesNotMatch(svg!, /<img/);
});

test("a click statement makes a box with a safe URL a link", () => {
  const draw = (click: string) => render(`flowchart LR\n  A[Parse] --> B\n  click A ${click}`)!;
  for (const click of ['"https://example.com/a?b=1&c=2"', 'href "https://example.com/a?b=1&c=2" "Open" _blank']) {
    const link = /<a href="https:\/\/example\.com\/a\?b=1&amp;c=2" target="_blank" rel="noopener noreferrer">(.*?)<\/a>/s.exec(draw(click));
    assert.match(link![1], /^<rect .*fill="transparent"\/><text>.*>Parse<\/tspan><\/text>$/s);
  }
  for (const click of [
    '"javascript:alert(1)"', '"JavaScript:alert(1)"', '"java\tscript:alert(1)"', '"\u0001javascript:alert(1)"', '"data:text/html,x"',
    '"file:///etc/passwd"', 'callback "Tooltip"', 'call callback() "Tooltip"', '""',
  ]) assert.doesNotMatch(draw(click), /<a /, click);
});

test("boxes grow with the measured width of their text", () => {
  const width = (svg: string | null) => Number(/width="([\d.]+)"/.exec(svg!)![1]);
  const source = "flowchart LR\n  A[漢字漢字漢字] --> B";
  assert.ok(width(render(source, 80, (text) => text.length * 2)) > width(render(source)));
});

test("a fenced mermaid block and a mermaid bundle contain their source", () => {
  const source = "flowchart LR\n  A --> B";
  const [block] = renderMarkdownBlocks(`\`\`\`mermaid\n${source}\n\`\`\``);
  assert.match(block, /^<jig-diagram><pre>.*A --&gt; B\n<\/code><\/pre><\/jig-diagram>$/s);
  assert.doesNotMatch(renderMarkdownBlocks("```js\nmermaid\n```")[0], /jig-diagram/);
  const view = bundleView({ "text/vnd.mermaid": source, "text/plain": "a diagram" });
  assert.deepEqual(view, { html: "<jig-diagram><pre class=\"block code\">flowchart LR\n  A --&gt; B</pre></jig-diagram>" });
});
