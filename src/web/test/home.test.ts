import assert from "node:assert/strict";
import { test } from "node:test";
import type { SessionEntry } from "$proxy";
import type { ProgramState } from "../src/live.ts";
import { homeSections } from "../src/sidebar/home.ts";

const entry = (id: string, mtime_ms: number) => ({ id, mtime_ms }) as SessionEntry;

function shown(entries: SessionEntry[], states: Record<string, ProgramState>, pinned: string[] = []) {
  return homeSections(entries, (item) => states[item.id] ?? "idle", new Set(pinned))
    .map(({ title, entries }) => [title, entries.map((item) => item.id)]);
}

test("sessions are grouped by whether they need the user, work, or are pinned", () => {
  const entries = [entry("a", 1), entry("b", 2), entry("c", 3), entry("d", 4), entry("e", 5), entry("f", 6)];
  const states: Record<string, ProgramState> = { a: "blocked", b: "working", c: "done", e: "error" };
  assert.deepEqual(shown(entries, states, ["b", "d"]), [
    ["Needs you", ["a"]],
    ["Working", ["b"]],
    ["Pinned", ["d"]],
    ["Recent", ["f", "e", "c"]],
  ]);
});

test("each group lists the latest change first and an empty group is left out", () => {
  assert.deepEqual(shown([entry("a", 1), entry("b", 3), entry("c", 3)], {}), [["Recent", ["c", "b", "a"]]]);
  assert.deepEqual(shown([], {}), []);
});
