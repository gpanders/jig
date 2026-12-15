import assert from "node:assert/strict";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { isHighlightLanguage, loadDocs, type DocsContext } from "../pages.ts";

const context: DocsContext = {
  file: (path) => (path === "examples/tools/build.lua" ? `https://code/${path}` : undefined),
  highlight: (code, lang) => `<pre class="hl" data-lang="${lang}">${code.length}</pre>`,
};

function withDocs(files: Record<string, string>, run: (dir: string) => void) {
  const dir = mkdtempSync(join(tmpdir(), "docs-"));
  try {
    for (const [name, text] of Object.entries(files)) writeFileSync(join(dir, name), text);
    run(dir);
  } finally {
    rmSync(dir, { recursive: true });
  }
}

const index = [
  "# Jig documentation",
  "",
  "| Page | Covers |",
  "| --- | --- |",
  "| [Keys](keys.md) | Keys. |",
  "| [Getting started](getting-started.md) | Start. |",
].join("\n");

test("docs pages load in the order of the index table", () => {
  withDocs(
    { "index.md": index, "getting-started.md": "# Getting started\n", "keys.md": "# Keys and actions\n" },
    (dir) => {
      const docs = loadDocs(dir, "/docs", context);
      assert.equal(docs.intro.title, "Jig documentation");
      assert.deepEqual(
        docs.pages.map((p) => [p.slug, p.title]),
        [
          ["keys", "Keys and actions"],
          ["getting-started", "Getting started"],
        ],
      );
    },
  );
});

test("a docs page missing from the index table fails the load", () => {
  withDocs({ "index.md": index, "getting-started.md": "# A\n", "keys.md": "# B\n", "web.md": "# C\n" }, (dir) => {
    assert.throws(() => loadDocs(dir, "/docs", context), /web\.md: not listed in index\.md/);
  });
});

test("links between docs pages become page links and must resolve", () => {
  const pages = {
    "index.md": index,
    "keys.md": "# Keys\n\n## Key syntax\n",
    "getting-started.md":
      "# Start\n\nSee [keys](./keys.md), [syntax](keys.md#key-syntax), [home](index.md), and [below](#install).\n\n## Install\n",
  };
  withDocs(pages, (dir) => {
    const html = loadDocs(dir, "/docs", context).pages[1].html;
    assert.match(html, /<a href="\/docs\/keys">keys<\/a>/);
    assert.match(html, /<a href="\/docs\/keys#key-syntax">syntax<\/a>/);
    assert.match(html, /<a href="\/docs\/">home<\/a>/);
    assert.match(html, /<a href="#install">below<\/a>/);
  });
  withDocs({ ...pages, "keys.md": "# Keys\n" }, (dir) => {
    assert.throws(() => loadDocs(dir, "/docs", context), /getting-started\.md: keys\.md#key-syntax: no such heading/);
  });
  withDocs({ ...pages, "keys.md": "# Keys\n\nSee [gone](gone.md).\n" }, (dir) => {
    assert.throws(() => loadDocs(dir, "/docs", context), /keys\.md: gone\.md: no such page/);
  });
  withDocs({ ...pages, "keys.md": "# Keys\n\nSee [bad](javascript:alert(1)).\n" }, (dir) => {
    assert.throws(() => loadDocs(dir, "/docs", context), /keys\.md: javascript:alert\(1\): unsupported link scheme/);
  });
});

test("loaded docs report their Markdown at their addresses with resolved links", () => {
  const pages = {
    "index.md": index,
    "keys.md": "# Keys\n\nSee [build](../examples/tools/build.lua) and [below](#key-syntax).\n\n## Key syntax\n",
    "getting-started.md": "# Start\n\nSee [syntax](keys.md#key-syntax).\n",
  };
  withDocs(pages, (dir) => {
    const markdown = new Map<string, string>();
    loadDocs(dir, "/docs", { ...context, markdown: (address, text) => markdown.set(address, text) });
    assert.deepEqual([...markdown.keys()], ["/docs", "/docs/keys", "/docs/getting-started"]);
    assert.match(markdown.get("/docs")!, /\[Keys\]\(\/docs\/keys\)/);
    assert.equal(
      markdown.get("/docs/keys"),
      "# Keys\n\nSee [build](https://code/examples/tools/build.lua) and [below](#key-syntax).\n\n## Key syntax\n",
    );
    assert.equal(markdown.get("/docs/getting-started"), "# Start\n\nSee [syntax](/docs/keys#key-syntax).\n");
  });
});

test("a link to a repository file points to the file and must exist", () => {
  const pages = {
    "index.md": index,
    "keys.md": "# Keys\n\nSee [build](../examples/tools/build.lua).\n",
    "getting-started.md": "# Start\n\nSee [the site](https://example.com/a.md).\n",
  };
  withDocs(pages, (dir) => {
    const docs = loadDocs(dir, "/docs", context);
    assert.match(docs.pages[0].html, /<a href="https:\/\/code\/examples\/tools\/build\.lua">build<\/a>/);
    assert.match(docs.pages[1].html, /<a href="https:\/\/example\.com\/a\.md">the site<\/a>/);
  });
  withDocs({ ...pages, "keys.md": "# Keys\n\nSee [gone](../examples/gone.lua).\n" }, (dir) => {
    assert.throws(() => loadDocs(dir, "/docs", context), /keys\.md: \.\.\/examples\/gone\.lua: no such file/);
  });
});

test("repeated headings get numbered ids, and a page lists its second-level headings", () => {
  const pages = {
    "index.md": index,
    "keys.md": "# Keys\n\n## Options\n\n### Options\n\n## `jig.key` calls\n",
    "getting-started.md": "# Start\n\nSee [nested](keys.md#options-1).\n",
  };
  withDocs(pages, (dir) => {
    const keys = loadDocs(dir, "/docs", context).pages[0];
    assert.match(keys.html, /<h2 id="options">Options<\/h2>/);
    assert.match(keys.html, /<h3 id="options-1">Options<\/h3>/);
    assert.deepEqual(keys.headings, [
      { id: "options", text: "Options" },
      { id: "jigkey-calls", text: "jig.key calls" },
    ]);
  });
});

test("code blocks with a language are highlighted", () => {
  const pages = {
    "index.md": index,
    "keys.md": "# Keys\n\n```lua\nlocal x = 1\n```\n\n```\nplain <text>\n```\n",
    "getting-started.md": "# Start\n",
  };
  withDocs(pages, (dir) => {
    const html = loadDocs(dir, "/docs", context).pages[0].html;
    assert.match(html, /<pre class="hl" data-lang="lua">11<\/pre>/);
    assert.match(html, /<pre><code>plain &lt;text&gt;\n<\/code><\/pre>/);
  });
});

test("raw HTML in docs is escaped while figure comments are preserved", () => {
  const pages = {
    "index.md": index,
    "keys.md": "# Keys\n\nUse <path> and <script>x</script>.\n\n<!-- figure agent-tree -->\n",
    "getting-started.md": "# Start\n",
  };
  withDocs(pages, (dir) => {
    const html = loadDocs(dir, "/docs", context).pages[0].html;
    assert.match(html, /&lt;path&gt;/);
    assert.match(html, /&lt;script&gt;x&lt;\/script&gt;/);
    assert.doesNotMatch(html, /<script>/);
    assert.match(html, /<!-- figure agent-tree -->/);
  });
});

test("the docs pages resolve every link and use supported code block languages", () => {
  const root = resolve(import.meta.dirname, "../..");
  const docs = loadDocs(resolve(root, "docs"), "/docs", {
    file: (path) => (existsSync(resolve(root, path)) ? `https://code/${path}` : undefined),
    highlight: (code, lang) => {
      if (!isHighlightLanguage(lang)) throw new Error(`no highlighting for ${lang}`);
      return `<pre>${code.length}</pre>`;
    },
  });
  assert.ok(docs.pages.length > 0);
});
