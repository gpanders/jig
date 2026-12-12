import assert from "node:assert/strict";
import { test } from "node:test";
import { docLink, exactHeading, pagesOf, search, sectionsOf } from "../src/docs/docs.ts";

const index = [
  "# Jig documentation",
  "",
  "| Page | Covers |",
  "| --- | --- |",
  "| [Keys and actions](keys.md) | Keys. |",
  "| [Sandbox](sandbox.md) | Limits. |",
].join("\n");

const keys = [
  "# Keys and actions",
  "",
  "Intro text.",
  "",
  "## Key syntax",
  "",
  "A key joins modifiers and a base key, such as `ctrl+s`.",
  "",
  "```lua",
  "# not a heading",
  "```",
  "",
  "## Options",
  "",
  "### Options",
  "",
  "## `jig.action`",
  "",
  "Registers an action.",
].join("\n");

const sandbox = ["# Sandbox", "", "## Commands", "", "A sandboxed command uses a key file."].join("\n");

const all = () => [...sectionsOf("keys", keys), ...sectionsOf("sandbox", sandbox)];

test("the pages are the index table's rows, in order", () => {
  assert.deepEqual(pagesOf(index), [
    { slug: "keys", title: "Keys and actions" },
    { slug: "sandbox", title: "Sandbox" },
  ]);
});

test("a page splits into sections at its headings, outside code blocks", () => {
  const sections = sectionsOf("keys", keys);
  assert.deepEqual(
    sections.map((s) => [s.id, s.heading]),
    [
      ["keys-and-actions", "Keys and actions"],
      ["key-syntax", "Key syntax"],
      ["options", "Options"],
      ["options-1", "Options"],
      ["jigaction", "jig.action"],
    ],
  );
  assert.match(sections[1].text, /# not a heading/);
  assert.equal(sections[0].pageTitle, "Keys and actions");
});

test("search ranks heading matches above text matches and needs every word", () => {
  const hits = search(all(), "key");
  assert.deepEqual(
    hits.map((h) => `${h.section.page}#${h.section.id}`),
    ["keys#keys-and-actions", "keys#key-syntax", "sandbox#commands"],
  );
  assert.match(hits[2].excerpt, /key file/);
  assert.deepEqual(
    search(all(), "base KEY").map((h) => h.section.id),
    ["key-syntax"],
  );
  assert.deepEqual(search(all(), "zebra"), []);
  assert.deepEqual(search(all(), "  "), []);
});

test("an exact heading match ignores case and code marks", () => {
  assert.equal(exactHeading(all(), "JIG.ACTION")?.id, "jigaction");
  assert.equal(exactHeading(all(), "key"), undefined);
});

test("links to pages, headings, and examples stay in the docs view", () => {
  assert.equal(docLink("keys.md"), "?p=keys");
  assert.equal(docLink("keys.md#key-syntax"), "?p=keys#key-syntax");
  assert.equal(docLink("#options"), "#options");
  assert.equal(docLink("../examples/tools/build.lua"), "?f=examples/tools/build.lua");
  assert.equal(docLink("https://example.com/a.md"), "https://example.com/a.md");
});
