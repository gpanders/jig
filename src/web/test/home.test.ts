import assert from "node:assert/strict";
import { test } from "node:test";
import type { SessionEntry } from "$proxy";
import type { ProgramState } from "../src/live.ts";
import { homeSections } from "../src/sidebar/home.ts";

const entry = (id: string, mtime_ms: number, project = "/jig") => ({ id, mtime_ms, cwd: project }) as SessionEntry;

function shown(
  entries: SessionEntry[],
  { states = {}, pinned = [], pinnedProjects = [] }: { states?: Record<string, ProgramState>; pinned?: string[]; pinnedProjects?: string[] } = {},
) {
  return homeSections(entries, {
    stateOf: (item) => states[item.id] ?? "idle",
    projectOf: (item) => item.cwd,
    pinned: new Set(pinned),
    pinnedProjects: new Set(pinnedProjects),
  }).map(({ title, project, entries }) => [project ?? title, entries.map((item) => item.id)]);
}

test("sessions that need the user, work, or are pinned come before the projects", () => {
  const entries = [entry("a", 1), entry("b", 2), entry("c", 3), entry("d", 4), entry("e", 5, "/cf"), entry("f", 6)];
  const states: Record<string, ProgramState> = { a: "blocked", b: "working", c: "done", e: "error" };
  assert.deepEqual(shown(entries, { states, pinned: ["b", "d"] }), [
    ["Needs you", ["a"]],
    ["Working", ["b"]],
    ["Pinned", ["d"]],
    ["/jig", ["f", "c"]],
    ["/cf", ["e"]],
  ]);
});

test("projects and their sessions list the latest change first", () => {
  assert.deepEqual(shown([entry("a", 1), entry("b", 3, "/cf"), entry("c", 3), entry("d", 2, "/cf")]), [
    ["/jig", ["c", "a"]],
    ["/cf", ["b", "d"]],
  ]);
  assert.deepEqual(shown([]), []);
});

test("a working session counts as its project's latest change", () => {
  const entries = [entry("a", 1), entry("b", 2, "/cf"), entry("c", 3)];
  assert.deepEqual(shown(entries, { states: { c: "working" } }), [["Working", ["c"]], ["/jig", ["a"]], ["/cf", ["b"]]]);
});

test("pinned projects come before other projects", () => {
  assert.deepEqual(shown([entry("a", 1), entry("b", 2, "/cf")], { pinnedProjects: ["/jig"] }), [["/jig", ["a"]], ["/cf", ["b"]]]);
});
