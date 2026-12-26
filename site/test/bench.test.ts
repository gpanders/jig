import { test } from "node:test";
import assert from "node:assert/strict";
import {
  groups,
  marked,
  merge,
  series,
  within,
  type Record,
} from "../src/lib/bench.ts";

const record = (
  commit: string,
  time: string,
  instructions: number,
): Record => ({
  commit,
  time,
  subject: `Change ${commit}`,
  families: [{ name: "wire", description: "Encodes messages." }],
  benchmarks: [
    {
      name: "wire.encode",
      family: "wire",
      instructions,
      allocations: 1,
      frees: 1,
      bytes: 8,
      peak: 8,
    },
  ],
});

test("merged history is in commit time order", () => {
  const history = merge(
    [record("b", "2026-12-02T00:00:00Z", 20)],
    [
      record("c", "2026-12-03T00:00:00Z", 30),
      record("a", "2026-12-01T00:00:00Z", 10),
    ],
  );
  assert.deepEqual(
    history.map((r) => r.commit),
    ["a", "b", "c"],
  );
});

test("a new record for a commit replaces the old one", () => {
  const history = merge(
    [record("a", "2026-12-01T00:00:00Z", 10)],
    [record("a", "2026-12-01T00:00:00Z", 11)],
  );
  assert.deepEqual(
    history.map((r) => r.benchmarks[0].instructions),
    [11],
  );
});

test("a series holds one point for each commit that ran the benchmark", () => {
  const extra = record("b", "2026-12-02T00:00:00Z", 20);
  extra.benchmarks.push({
    name: "wire.decode",
    instructions: 5,
    allocations: 0,
    frees: 0,
    bytes: 0,
    peak: 0,
  });
  const all = series(
    [record("a", "2026-12-01T00:00:00Z", 10), extra],
    (r) => r.benchmarks,
  );
  assert.deepEqual(
    all.map((s) => [s.name, s.points.map((p) => [p.commit, p.instructions])]),
    [
      [
        "wire.encode",
        [
          ["a", 10],
          ["b", 20],
        ],
      ],
      ["wire.decode", [["b", 5]]],
    ],
  );
});

test("benchmarks are grouped by the latest record's families", () => {
  const latest = record("b", "2026-12-02T00:00:00Z", 20);
  latest.benchmarks.push({
    name: "old",
    instructions: 5,
    allocations: 0,
    frees: 0,
    bytes: 0,
    peak: 0,
  });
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

const days = [1, 2, 10, 20, 21].map((day, i) =>
  record(`c${i}`, `2026-12-${String(day).padStart(2, "0")}T12:00:00Z`, i),
);
const commits = (history: Record[]) => history.map((r) => r.commit);

test("a day range keeps the records within that many days of the latest record", () => {
  assert.deepEqual(commits(within(days, { days: 11 })), ["c2", "c3", "c4"]);
  assert.deepEqual(commits(within(days, { days: 1 })), ["c3", "c4"]);
});

test("a time range keeps the records from its start to its end", () => {
  const range = { from: "2026-12-02T12:00:00Z", to: "2026-12-20T12:00:00Z" };
  assert.deepEqual(commits(within(days, range)), ["c1", "c2", "c3"]);
});

test("the full range keeps every record", () => {
  assert.deepEqual(commits(within(days, { all: true })), commits(days));
  assert.deepEqual(within([], { days: 7 }), []);
});

test("the marked changes are the steps of at least the threshold, newest first", () => {
  const values = [100, 104, 104, 52, 53, 53.1];
  const history = values.map((n, i) =>
    record(`c${i}`, `2026-12-0${i + 1}T00:00:00Z`, n),
  );
  const changes = marked(
    series(history, (r) => r.benchmarks),
    "instructions",
    0.01,
  );
  assert.deepEqual(
    changes.map((c) => [
      c.name,
      c.point.commit,
      Math.round(c.change * 1000) / 1000,
    ]),
    [
      ["wire.encode", "c4", 0.019],
      ["wire.encode", "c3", -0.5],
      ["wire.encode", "c1", 0.04],
    ],
  );
});

test("a step from zero is marked as a change of 100%", () => {
  const history = [0, 10, 10].map((n, i) =>
    record(`c${i}`, `2026-12-0${i + 1}T00:00:00Z`, n),
  );
  const changes = marked(
    series(history, (r) => r.benchmarks),
    "instructions",
    0.01,
  );
  assert.deepEqual(
    changes.map((c) => [c.point.commit, c.change]),
    [["c1", 1]],
  );
});

test("the marked changes of several benchmarks are merged newest first", () => {
  const history = [100, 150, 150, 90].map((n, i) => ({
    ...record(`c${i}`, `2026-12-0${i + 1}T00:00:00Z`, n),
    benchmarks: [
      {
        name: "wire.encode",
        family: "wire",
        instructions: n,
        allocations: 1,
        frees: 1,
        bytes: 8,
        peak: 8,
      },
      {
        name: "wire.decode",
        family: "wire",
        instructions: i < 2 ? 100 : 200,
        allocations: 1,
        frees: 1,
        bytes: 8,
        peak: 8,
      },
    ],
  }));
  const changes = marked(
    series(history, (r) => r.benchmarks),
    "instructions",
    0.01,
  );
  assert.deepEqual(
    changes.map((c) => [c.name, c.point.commit]),
    [
      ["wire.encode", "c3"],
      ["wire.decode", "c2"],
      ["wire.encode", "c1"],
    ],
  );
});
