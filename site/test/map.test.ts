import { test } from "node:test";
import assert from "node:assert/strict";
import { moduleMap, type Facts } from "../src/lib/map.ts";

const facts: Facts = {
  imports: {
    layers: [
      { name: "base", may_import: [] },
      { name: "protocol", may_import: ["base"] },
      { name: "providers", may_import: ["base", "protocol"] },
      { name: "session", may_import: ["base", "providers/provider.zig"] },
      { name: "tools", may_import: ["base", "session"] },
    ],
    exceptions: [{ from: "providers/gemini.zig", to: "tools/tools.zig" }],
    links: [
      { from: "protocol", to: "base", imports: 4 },
      { from: "providers", to: "tools", imports: 1 },
      { from: "session", to: "providers", imports: 2 },
      { from: "tools", to: "base", imports: 9 },
    ],
  },
  files: [
    { path: "base/list.zig", lines: 40, tests: 10 },
    { path: "base/pending.zig", lines: 60, tests: 25 },
    { path: "main.zig", lines: 12, tests: 0 },
    { path: "tools/tools.zig", lines: 300, tests: 100 },
  ],
};

test("a module sits one row above the highest module it may import", () => {
  const rows = Object.fromEntries(moduleMap(facts).modules.map((m) => [m.name, m.row]));
  assert.deepEqual(rows, { base: 0, protocol: 1, providers: 2, session: 3, tools: 4 });
});

test("modules on one row keep their config order", () => {
  const map = moduleMap({
    ...facts,
    imports: { ...facts.imports, layers: [{ name: "base", may_import: [] }, { name: "net", may_import: ["base"] }, { name: "protocol", may_import: ["base"] }] },
  });
  assert.deepEqual(map.modules.map((m) => [m.name, m.row, m.column]), [["base", 0, 0], ["net", 1, 0], ["protocol", 1, 1]]);
});

test("an edge is used, allowed but unused, or an exception", () => {
  const edges = moduleMap(facts).edges.map((e) => `${e.from}>${e.to}:${e.kind}:${e.imports}`);
  assert.deepEqual(edges.sort(), [
    "protocol>base:used:4",
    "providers>base:unused:0",
    "providers>protocol:unused:0",
    "providers>tools:exception:1",
    "session>base:unused:0",
    "session>providers:used:2",
    "tools>base:used:9",
    "tools>session:unused:0",
  ]);
});

test("a module lists its files by size and sums their lines and test lines", () => {
  const byName = Object.fromEntries(moduleMap(facts).modules.map((m) => [m.name, m]));
  assert.equal(byName.base.lines, 100);
  assert.equal(byName.base.tests, 35);
  assert.deepEqual(byName.base.files, [
    { path: "base/pending.zig", lines: 60, tests: 25 },
    { path: "base/list.zig", lines: 40, tests: 10 },
  ]);
  assert.equal(byName.session.lines, 0);
  assert.equal(byName.session.tests, 0);
});
