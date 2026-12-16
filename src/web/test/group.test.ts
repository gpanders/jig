import assert from "node:assert/strict";
import { test } from "node:test";
import { partitionToolGroup, toolLabel } from "../src/transcript/group.ts";
import type { Tool } from "../src/transcript/model.svelte.ts";

function fakeTool(id: string, name: string, state: Tool["state"] = "done", held: Tool["held"] = "none"): Tool {
  return {
    kind: "tool",
    call: { id, parent: null, name, summary: { text: "", runs: [] }, body: [] },
    state,
    held,
  } as unknown as Tool;
}

test("partitionToolGroup separates running calls and the active tail while grouping earlier done and failed calls", () => {
  const calls = [
    fakeTool("1", "read"),
    fakeTool("2", "edit"),
    fakeTool("3", "edit", "failed"),
    fakeTool("4", "bash", "running"),
    fakeTool("5", "read", "failed"),
    fakeTool("6", "read"),
    fakeTool("7", "read"),
    fakeTool("8", "read"),
    fakeTool("9", "read"),
  ];
  const segments = partitionToolGroup(calls, true);
  assert.deepEqual(
    segments.map((s) => (s.kind === "single" ? ["single", s.tool.call.id] : ["group", s.calls.map((c) => c.call.id)])),
    [
      ["group", ["1", "2", "3"]],
      ["single", "4"],
      ["group", ["5", "6"]],
      ["single", "7"],
      ["single", "8"],
      ["single", "9"],
    ],
  );
});

test("partitionToolGroup keeps a run of done calls in one group", () => {
  const calls = [fakeTool("1", "edit"), fakeTool("2", "edit"), fakeTool("3", "read")];
  const segments = partitionToolGroup(calls, false);
  assert.equal(segments.length, 1);
  assert.equal(segments[0].kind, "group");
  if (segments[0].kind === "group") {
    assert.deepEqual(segments[0].calls.map((c) => c.call.id), ["1", "2", "3"]);
  }
});

test("compact tool labels retain the local name and fall back to the full name", () => {
  assert.equal(toolLabel("compact", "bash", true), "");
  assert.equal(toolLabel("compact", "bash", false), "bash");
  for (const name of ["list", "search"]) {
    const full = "db." + name;
    assert.equal(toolLabel("compact", full, true), name);
    assert.equal(toolLabel("compact", full, false), full);
    assert.equal(toolLabel("both", full, true), full);
    assert.equal(toolLabel("name", full, true), full);
    assert.equal(toolLabel("neither", full, true), "");
  }
});

test("active groups roll after five results and coalesce failures past the tail", () => {
  const calls = Array.from({ length: 7 }, (_, i) => fakeTool(String(i), "read", i === 3 ? "failed" : "done"));
  const rows = (n: number, active = true) => partitionToolGroup(calls.slice(0, n), active)
    .map(s => s.kind === "group" ? s.calls.length : s.tool.call.id);
  assert.deepEqual(rows(4), ["0", "1", "2", "3"]);
  assert.deepEqual(rows(5), [2, "2", "3", "4"]);
  assert.deepEqual(rows(7), [4, "4", "5", "6"]);
  assert.deepEqual(rows(7, false), [7]);
  calls[3].open = true;
  assert.deepEqual(rows(7, false), [3, "3", 3]);
});

test("active groups coalesce the earliest tail item when a new visible call starts", () => {
  const rows = (calls: Tool[]) => partitionToolGroup(calls, true)
    .map((s) => s.kind === "group" ? s.calls.length : s.tool.call.id);

  const fourDone = [
    fakeTool("0", "read"),
    fakeTool("1", "read"),
    fakeTool("2", "read"),
    fakeTool("3", "read"),
  ];
  assert.deepEqual(rows([...fourDone, fakeTool("4", "bash", "running", "hidden")]), ["0", "1", "2", "3", "4"]);
  assert.deepEqual(rows([...fourDone, fakeTool("4", "bash", "running", "none")]), [2, "2", "3", "4"]);

  const fiveDone = [...fourDone, fakeTool("4", "bash", "done", "none")];
  assert.deepEqual(rows(fiveDone), [2, "2", "3", "4"]);
  assert.deepEqual(rows([...fiveDone, fakeTool("5", "bash", "running", "hidden")]), [2, "2", "3", "4", "5"]);
  assert.deepEqual(rows([...fiveDone, fakeTool("5", "bash", "running", "none")]), [3, "3", "4", "5"]);
});

test("an active group coalesces failed calls past the tail while keeping the tail standalone", () => {
  const calls = Array.from({ length: 6 }, (_, i) => fakeTool(String(i), "db.search", "failed"));
  const active = partitionToolGroup(calls, true);
  assert.deepEqual(
    active.map(s => s.kind === "group" ? s.calls.length : s.tool.call.id),
    [3, "3", "4", "5"],
  );
  const settled = partitionToolGroup(calls, false);
  assert.equal(settled.length, 1);
  assert.equal(settled[0].kind, "group");
  assert.equal(partitionToolGroup(calls.slice(0, 1), false)[0].kind, "single");
});
