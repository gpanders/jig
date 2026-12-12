import assert from "node:assert/strict";
import { test } from "node:test";
import { search, sectionsOf } from "../src/lib/search.ts";

const keys = {
  title: "Keys and actions",
  html: [
    '<h1 id="keys-and-actions">Keys and actions</h1>',
    "<p>Bind keys &amp; run actions.</p>",
    '<h2 id="bind-keys">Bind <code>keys</code></h2>',
    "<p>A key joins modifiers and a base key.</p>",
    '<pre><code>jig.keys = {}\n</code></pre>',
    '<h3 id="core-actions">Core actions</h3>',
    "<p>Core actions stop the agent.</p>",
  ].join("\n"),
};

const sandbox = {
  title: "Sandbox",
  html: '<h1 id="sandbox">Sandbox</h1>\n<p>A sandboxed command reads a key file.</p>',
};

const all = [
  ...sectionsOf(keys, "/docs/keys", "Docs"),
  ...sectionsOf(sandbox, "/docs/architecture/sandbox", "Guide"),
];

test("a rendered page splits into sections at its headings, as plain text", () => {
  assert.deepEqual(
    sectionsOf(keys, "/docs/keys", "Docs"),
    [
      { group: "Docs", page: "Keys and actions", heading: "Keys and actions", href: "/docs/keys", text: "Bind keys & run actions." },
      {
        group: "Docs",
        page: "Keys and actions",
        heading: "Bind keys",
        href: "/docs/keys#bind-keys",
        text: "A key joins modifiers and a base key. jig.keys = {}",
      },
      {
        group: "Docs",
        page: "Keys and actions",
        heading: "Core actions",
        href: "/docs/keys#core-actions",
        text: "Core actions stop the agent.",
      },
    ],
  );
});

test("search ranks heading matches above text matches and needs every word", () => {
  assert.deepEqual(
    search(all, "KEY").map((hit) => hit.section.href),
    ["/docs/keys", "/docs/keys#bind-keys", "/docs/architecture/sandbox"],
  );
  assert.deepEqual(
    search(all, "core stop").map((hit) => hit.section.href),
    ["/docs/keys#core-actions"],
  );
  assert.deepEqual(search(all, "zebra"), []);
  assert.deepEqual(search(all, " "), []);
});

test("an excerpt starts near the first match", () => {
  const long = { title: "Long", html: `<h1 id="long">Long</h1><p>${"filler ".repeat(40)}needle here</p>` };
  const [hit] = search(sectionsOf(long, "/long", "Docs"), "needle");
  assert.match(hit.excerpt, /^….*needle here$/);
});
