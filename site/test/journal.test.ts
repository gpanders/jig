import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { Disk, holds, operations } from "../src/lib/journal.ts";

const module = new WebAssembly.Module(readFileSync(new URL("../../zig-out/review/journal.wasm", import.meta.url)));
const all = 1_000_000;

test("without a crash the journal keeps every prompt", () => {
  const outcome = new Disk(module).crash(1, all);
  assert.ok(outcome.finished);
  assert.deepEqual(outcome.kept, ["one", "two", "three", "four"]);
  assert.deepEqual(outcome.written, outcome.kept);
});

test("a crash after N operations stops the journal after its Nth operation", () => {
  const disk = new Disk(module);
  const ops = operations(disk.crash(1, all).trace);
  assert.ok(ops.some((op) => op.kind === "sync"));
  for (const n of [5, 12, 30]) assert.equal(operations(disk.crash(1, n).trace).length, n);
});

test("a crash without faults keeps every write that finished", () => {
  const disk = new Disk(module);
  const final = disk.crash(1, all).file ?? "";
  for (const n of [14, 24, 31]) {
    const outcome = disk.crash(1, n, 0);
    assert.ok(final.startsWith(outcome.file ?? "x"), `crash after ${n} operations`);
    assert.ok(operations(outcome.trace).every((op) => op.fate === undefined || op.fate === "landed"));
  }
});

test("a crash reports the fate of each write that was not synced", () => {
  const disk = new Disk(module);
  const fates = new Set<string>();
  for (let seed = 0; seed < 5; seed++) for (let n = 0; n < 40; n++) for (const op of operations(disk.crash(seed, n).trace)) if (op.fate) fates.add(op.fate);
  assert.ok(fates.has("lost"));
  assert.ok(fates.has("reordered"));
});

test("a session keeps every acknowledged prompt after a power loss at any operation", () => {
  const disk = new Disk(module);
  const length = operations(disk.crash(0, all).trace).length;
  for (let seed = 0; seed < 8; seed++) {
    for (let n = 0; n <= length; n++) assert.ok(holds(disk.crash(seed, n)), `seed ${seed}, crash after ${n} operations`);
  }
});
