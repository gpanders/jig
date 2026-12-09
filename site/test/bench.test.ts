import { test } from "node:test";
import assert from "node:assert/strict";
import { groups, merge, series, type Record } from "../src/lib/bench.ts";

const record = (commit: string, time: string, instructions: number): Record => ({
  commit,
  time,
  subject: `Change ${commit}`,
  families: [{ name: "wire", description: "Encodes messages." }],
  benchmarks: [{ name: "wire.encode", family: "wire", instructions, allocations: 1, frees: 1, bytes: 8, peak: 8 }],
});

test("merged history is in commit time order", () => {
  const history = merge(
    [record("b", "2026-12-02T00:00:00Z", 20)],
    [record("c", "2026-12-03T00:00:00Z", 30), record("a", "2026-12-01T00:00:00Z", 10)],
  );
  assert.deepEqual(
    history.map((r) => r.commit),
    ["a", "b", "c"],
  );
});

test("a new record for a commit replaces the old one", () => {
  const history = merge([record("a", "2026-12-01T00:00:00Z", 10)], [record("a", "2026-12-01T00:00:00Z", 11)]);
  assert.deepEqual(
    history.map((r) => r.benchmarks[0].instructions),
    [11],
  );
});

test("a series holds one point for each commit that ran the benchmark", () => {
  const extra = record("b", "2026-12-02T00:00:00Z", 20);
  extra.benchmarks.push({ name: "wire.decode", instructions: 5, allocations: 0, frees: 0, bytes: 0, peak: 0 });
  const all = series([record("a", "2026-12-01T00:00:00Z", 10), extra], (r) => r.benchmarks);
  assert.deepEqual(
    all.map((s) => [s.name, s.points.map((p) => [p.commit, p.instructions])]),
    [
      ["wire.encode", [["a", 10], ["b", 20]]],
      ["wire.decode", [["b", 5]]],
    ],
  );
});

test("benchmarks are grouped by the latest record's families", () => {
  const latest = record("b", "2026-12-02T00:00:00Z", 20);
  latest.benchmarks.push({ name: "old", instructions: 5, allocations: 0, frees: 0, bytes: 0, peak: 0 });
  assert.deepEqual(
    groups([record("a", "2026-12-01T00:00:00Z", 10), latest]).map((g) => [
      g.name,
      g.description,
      g.series.map((s) => s.name),
    ]),
    [
      ["wire", "Encodes messages.", ["wire.encode"]],
      ["", "", ["old"]],
    ],
  );
});
