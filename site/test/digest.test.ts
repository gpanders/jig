import { test } from "node:test";
import assert from "node:assert/strict";
import { diffFacts, newCommits, prompt, replyText, type Commit } from "../src/lib/digest.ts";
import type { Facts } from "../src/lib/map.ts";
import { parseLog } from "../commits.ts";

const commit = (id: string, subject = `Change ${id}`, body = ""): Commit => ({
  id,
  date: "2026-12-08T00:00:00Z",
  subject,
  body,
});

const before: Facts = {
  imports: {
    layers: [
      { name: "base", may_import: [] },
      { name: "core", may_import: ["base"] },
    ],
    exceptions: [{ from: "core/a.zig", to: "net" }],
    links: [{ from: "core", to: "base", imports: 3 }],
  },
  files: [
    { path: "base/a.zig", lines: 100, tests: 40 },
    { path: "core/a.zig", lines: 200, tests: 50 },
    { path: "core/b.zig", lines: 10, tests: 0 },
  ],
};

const after: Facts = {
  imports: {
    layers: [
      { name: "base", may_import: [] },
      { name: "core", may_import: ["base", "net"] },
      { name: "net", may_import: ["base"] },
    ],
    exceptions: [],
    links: [
      { from: "core", to: "base", imports: 5 },
      { from: "core", to: "net", imports: 1 },
    ],
  },
  files: [
    { path: "base/a.zig", lines: 100, tests: 40 },
    { path: "core/a.zig", lines: 260, tests: 70 },
    { path: "net/http.zig", lines: 300, tests: 90 },
  ],
};

test("new commits end at the last summarized commit", () => {
  const commits = [commit("c"), commit("b"), commit("a")];
  assert.deepEqual(
    newCommits(commits, "a", 30).map((c) => c.id),
    ["c", "b"],
  );
  assert.deepEqual(newCommits(commits, "c", 30), []);
});

test("without a known last commit, the newest commits up to the limit are new", () => {
  const commits = [commit("c"), commit("b"), commit("a")];
  assert.deepEqual(
    newCommits(commits, undefined, 2).map((c) => c.id),
    ["c", "b"],
  );
  assert.deepEqual(
    newCommits(commits, "x", 2).map((c) => c.id),
    ["c", "b"],
  );
});

test("the facts diff lists added and removed import links between modules", () => {
  const diff = diffFacts(before, after);
  assert.deepEqual(diff.links.added, [{ from: "core", to: "net" }]);
  assert.deepEqual(diff.links.removed, []);
});

test("the facts diff lists changed layer rules and exceptions", () => {
  const diff = diffFacts(before, after);
  assert.deepEqual(diff.layers, [
    { name: "core", added: ["net"], removed: [] },
    { name: "net", added: ["base"], removed: [] },
  ]);
  assert.deepEqual(diff.exceptions.added, []);
  assert.deepEqual(diff.exceptions.removed, [{ from: "core/a.zig", to: "net" }]);
});

test("the facts diff lists added and removed files", () => {
  const diff = diffFacts(before, after);
  assert.deepEqual(diff.files.added, ["net/http.zig"]);
  assert.deepEqual(diff.files.removed, ["core/b.zig"]);
});

test("the facts diff lists the modules whose line counts changed", () => {
  const diff = diffFacts(before, after);
  assert.deepEqual(diff.modules, [
    { name: "core", lines: [210, 260], tests: [50, 70] },
    { name: "net", lines: [0, 300], tests: [0, 90] },
  ]);
});

test("identical facts have an empty diff", () => {
  const diff = diffFacts(after, after);
  assert.deepEqual(diff, {
    links: { added: [], removed: [] },
    layers: [],
    exceptions: { added: [], removed: [] },
    files: { added: [], removed: [] },
    modules: [],
  });
});

test("the prompt holds every commit subject within the character limit", () => {
  const commits = Array.from({ length: 40 }, (_, i) => commit(`${i}`, `Subject ${i}`, "x".repeat(2000)));
  const text = prompt(commits, diffFacts(before, after), 8000);
  assert.ok(text.length <= 8000, `${text.length} characters`);
  for (let i = 0; i < 40; i += 1) assert.ok(text.includes(`Subject ${i}`), `Subject ${i}`);
  assert.ok(text.includes("core -> net"));
});

test("the prompt keeps commit bodies that fit", () => {
  const text = prompt([commit("a", "Add a cache", "The cache holds parsed records.")], diffFacts(after, after), 8000);
  assert.ok(text.includes("The cache holds parsed records."));
});

test("a git log in the commit format parses into commits", () => {
  const log = ["a1\x1f2026-12-08T01:00:00Z\x1fAdd a cache\x1fThe cache holds records.\n", "b2\x1f2026-12-07T01:00:00Z\x1fFix a typo\x1f"].join("\0");
  assert.deepEqual(parseLog(log), [
    { id: "a1", date: "2026-12-08T01:00:00Z", subject: "Add a cache", body: "The cache holds records." },
    { id: "b2", date: "2026-12-07T01:00:00Z", subject: "Fix a typo", body: "" },
  ]);
});

test("the reply text comes from a chat completion or a plain response", () => {
  assert.equal(replyText({ choices: [{ message: { content: "Summary." } }] }), "Summary.");
  assert.equal(replyText({ response: "Summary." }), "Summary.");
  assert.throws(() => replyText({ choices: [] }), /no reply text/);
});
