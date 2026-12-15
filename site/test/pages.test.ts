import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { isHighlightLanguage, loadPages, renderPage, symbolLine } from "../pages.ts";

const files: Record<string, string> = {
  "core/Loop.zig": ["const std = @import(\"std\");", "", "pub fn advanceAgent(self: *Loop) void {", "    _ = self;", "}"].join("\n"),
  "core/Agent.zig": ["fn step() void {}", "const step_count = 1;", "fn reset() void {}", "fn reset() void {}"].join("\n"),
};

const context = {
  read: (path: string) => files[path],
  blob: (path: string, line?: number) => `https://code/${path}${line ? `#L${line}` : ""}`,
  section: (number: number) => (number === 9 ? "/docs/journal" : undefined),
};

test("a code span with a source path links to the file", () => {
  const { html } = renderPage("See `core/Loop.zig`.", context);
  assert.match(html, /<a href="https:\/\/code\/core\/Loop\.zig"><code>core\/Loop\.zig<\/code><\/a>/);
});

test("a code span with a symbol links to the line that declares it", () => {
  const { html } = renderPage("See `core/Loop.zig:advanceAgent`.", context);
  assert.match(html, /<a href="https:\/\/code\/core\/Loop\.zig#L3"><code>core\/Loop\.zig:advanceAgent<\/code><\/a>/);
});

test("a link to a source symbol keeps its text and points to the declaring line", () => {
  const { html } = renderPage("Then [`Loop.advanceAgent`](core/Loop.zig:advanceAgent) runs.", context);
  assert.match(html, /<a href="https:\/\/code\/core\/Loop\.zig#L3"><code>Loop\.advanceAgent<\/code><\/a>/);
  assert.throws(() => renderPage("[it](core/Loop.zig:gone)", context), /gone/);
});

test("a code span that is not a source path stays plain code", () => {
  const { html } = renderPage("Run `jig serve --stdio` and read `<session id>/sock`.", context);
  assert.doesNotMatch(html, /<a /);
  assert.match(html, /<code>jig serve --stdio<\/code>/);
});

test("an unknown file fails the render", () => {
  assert.throws(() => renderPage("See `core/Gone.zig`.", context), /core\/Gone\.zig/);
});

test("a symbol is declared by exactly one function, constant or variable", () => {
  assert.equal(symbolLine(files["core/Agent.zig"], "step"), 1);
  assert.equal(symbolLine(files["core/Agent.zig"], "step_count"), 2);
  assert.throws(() => symbolLine(files["core/Agent.zig"], "reset"), /2 declarations/);
  assert.throws(() => symbolLine(files["core/Agent.zig"], "missing"), /no declaration/);
});

test("a qualified symbol is declared inside the named container", () => {
  const text = [
    "const Bell = struct {",
    "    fn ring() void {}",
    "};",
    "const Door = struct {",
    "    const Inner = struct {",
    "        fn ring() void {}",
    "    };",
    "    fn ring() void {}",
    "};",
  ].join("\n");
  assert.equal(symbolLine(text, "Bell.ring"), 2);
  assert.equal(symbolLine(text, "Door.ring"), 8);
  assert.equal(symbolLine(text, "Door.Inner.ring"), 6);
  assert.throws(() => symbolLine(text, "ring"), /3 declarations/);
  assert.throws(() => symbolLine(text, "Bell.open"), /no declaration of Bell\.open/);
});

test("a section reference links to that section's page", () => {
  const { html } = renderPage("The core trims it (section 9). Section 9 has the details.", context);
  assert.match(html, /\(<a href="\/docs\/journal">section 9<\/a>\)/);
  assert.match(html, /<a href="\/docs\/journal">Section 9<\/a> has the details\./);
  assert.throws(() => renderPage("See section 15.", context), /section 15/);
});

test("links do not emit nested anchors for code spans or section references", () => {
  const { html } = renderPage("[`core/Loop.zig` in section 9](core/Loop.zig:advanceAgent)", context);
  assert.equal((html.match(/<a /g) ?? []).length, 1);
  assert.match(html, /<a href="https:\/\/code\/core\/Loop\.zig#L3"><code>core\/Loop\.zig<\/code> in section 9<\/a>/);
});

test("the Markdown of a page has resolved link targets and keeps the rest of the text", () => {
  const { markdown } = renderPage("# T\n\nSee [`advanceAgent`](core/Loop.zig:advanceAgent) and `core/Loop.zig`.\n", context);
  assert.equal(markdown, "# T\n\nSee [`advanceAgent`](https://code/core/Loop.zig#L3) and `core/Loop.zig`.\n");
});

test("loaded pages report their Markdown at their addresses", () => {
  const dir = mkdtempSync(join(tmpdir(), "pages-"));
  try {
    writeFileSync(join(dir, "index.md"), "# jig\n");
    writeFileSync(join(dir, "01-the-big-picture.md"), "# 1. The big picture\n");
    const markdown = new Map<string, string>();
    loadPages(dir, "/docs", { ...context, markdown: (address, text) => markdown.set(address, text) });
    assert.deepEqual([...markdown], [
      ["/docs", "# jig\n"],
      ["/docs/the-big-picture", "# 1. The big picture\n"],
    ]);
  } finally {
    rmSync(dir, { recursive: true });
  }
});

test("the title is the first heading, and headings get ids", () => {
  const { title, html } = renderPage("# 3. The Loop\n\n## Workers and hand-off\n\nText.", context);
  assert.equal(title, "3. The Loop");
  assert.match(html, /<h2 id="workers-and-hand-off">Workers and hand-off<\/h2>/);
});

test("pages load in section order, with the intro apart and links between sections", () => {
  const dir = mkdtempSync(join(tmpdir(), "pages-"));
  try {
    writeFileSync(join(dir, "index.md"), "# jig\n\nStart at section 1.");
    writeFileSync(join(dir, "02-the-loop.md"), "# 2. The Loop\n\nAfter section 1.");
    writeFileSync(join(dir, "01-the-big-picture.md"), "# 1. The big picture\n");
    const pages = loadPages(dir, "/docs", context);
    assert.equal(pages.intro.title, "jig");
    assert.match(pages.intro.html, /<a href="\/docs\/the-big-picture">section 1<\/a>/);
    assert.deepEqual(
      pages.sections.map((s) => [s.number, s.slug, s.title]),
      [
        [1, "the-big-picture", "1. The big picture"],
        [2, "the-loop", "2. The Loop"],
      ],
    );
  } finally {
    rmSync(dir, { recursive: true });
  }
});

test("the guide pages resolve every file, symbol, and section link against src", () => {
  const source = resolve(import.meta.dirname, "../../src");
  const pages = loadPages(resolve(import.meta.dirname, "../content"), "/docs", {
    read: (path) => {
      const file = resolve(source, path);
      return existsSync(file) ? readFileSync(file, "utf8") : undefined;
    },
    blob: (path, line) => `https://code/${path}${line ? `#L${line}` : ""}`,
    highlight: (code, lang) => {
      if (!isHighlightLanguage(lang)) throw new Error(`no highlighting for ${lang}`);
      return `<pre>${code.length}</pre>`;
    },
  });
  assert.ok(pages.sections.length > 0);
});
