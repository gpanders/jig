import assert from "node:assert/strict";
import { test } from "node:test";
import { readOptions, resolve } from "../src/options.ts";
import { defaultToolGroupMin, partitionToolGroup, toolLabel } from "../src/transcript/group.ts";
import type { Tool } from "../src/transcript/model.svelte.ts";

function fakeTool(id: string, name: string, state: Tool["state"] = "done", held: Tool["held"] = "none"): Tool {
  return {
    kind: "tool",
    call: { call_id: id, parent: null, name, summary: { text: "", runs: [] }, body: [] },
    state,
    held,
  } as unknown as Tool;
}

test("partitionToolGroup leaves 1 to 3 calls standalone by default and groups 4 or more", () => {
  assert.equal(defaultToolGroupMin, 4);
  const three = [fakeTool("1", "edit"), fakeTool("2", "edit"), fakeTool("3", "read")];
  assert.deepEqual(
    partitionToolGroup(three, false).map((s) => s.kind),
    ["single", "single", "single"],
  );
  const four = [...three, fakeTool("4", "bash")];
  const settled = partitionToolGroup(four, false);
  assert.equal(settled.length, 1);
  assert.equal(settled[0].kind, "group");
  if (settled[0].kind === "group") {
    assert.deepEqual(settled[0].calls.map((c) => c.call.call_id), ["1", "2", "3", "4"]);
  }
});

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
  const segments = partitionToolGroup(calls, true, 2);
  assert.deepEqual(
    segments.map((s) => (s.kind === "single" ? ["single", s.tool.call.call_id] : ["group", s.calls.map((c) => c.call.call_id)])),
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

test("icon tool labels retain the local name and fall back to the full name", () => {
  assert.equal(toolLabel("icon", "bash", true), "");
  assert.equal(toolLabel("icon", "bash", false), "bash");
  for (const name of ["list", "search"]) {
    const full = "db." + name;
    assert.equal(toolLabel("icon", full, true), name);
    assert.equal(toolLabel("icon", full, false), full);
    assert.equal(toolLabel("both", full, true), full);
    assert.equal(toolLabel("name", full, true), full);
    assert.equal(toolLabel("neither", full, true), "");
  }
});

test("active groups roll after tail + min results and coalesce failures past the tail", () => {
  const calls = Array.from({ length: 8 }, (_, i) => fakeTool(String(i), "read", i === 3 ? "failed" : "done"));
  const rows = (n: number, active = true, min = defaultToolGroupMin) =>
    partitionToolGroup(calls.slice(0, n), active, min)
      .map((s) => (s.kind === "group" ? s.calls.length : s.tool.call.call_id));
  assert.deepEqual(rows(6), ["0", "1", "2", "3", "4", "5"]);
  assert.deepEqual(rows(7), [4, "4", "5", "6"]);
  assert.deepEqual(rows(7, false), [7]);
  assert.deepEqual(rows(4, true, 2), ["0", "1", "2", "3"]);
  assert.deepEqual(rows(5, true, 2), [2, "2", "3", "4"]);
  calls[3].open = true;
  assert.deepEqual(rows(7, false, 2), [3, "3", 3]);
  assert.deepEqual(rows(7, false, 4), ["0", "1", "2", "3", "4", "5", "6"]);
});

test("active groups coalesce the earliest tail item when a new visible call starts", () => {
  const rows = (calls: Tool[], min = 2) => partitionToolGroup(calls, true, min)
    .map((s) => (s.kind === "group" ? s.calls.length : s.tool.call.call_id));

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
  const calls = Array.from({ length: 7 }, (_, i) => fakeTool(String(i), "db.search", "failed"));
  const active = partitionToolGroup(calls, true);
  assert.deepEqual(
    active.map((s) => (s.kind === "group" ? s.calls.length : s.tool.call.call_id)),
    [4, "4", "5", "6"],
  );
  const settled = partitionToolGroup(calls, false);
  assert.equal(settled.length, 1);
  assert.equal(settled[0].kind, "group");
  assert.equal(partitionToolGroup(calls.slice(0, 1), false)[0].kind, "single");
});

test("readOptions validates tool_group_min as an integer of at least 2", () => {
  assert.equal(resolve(readOptions({}).given, {}).tool_group_min, 4);
  assert.equal(resolve(readOptions({ tool_group_min: 2 }).given, {}).tool_group_min, 2);
  assert.equal(resolve(readOptions({ tool_group_min: 6 }).given, {}).tool_group_min, 6);
  for (const bad of [0, 1, -2, 2.5, "4"]) {
    const res = readOptions({ tool_group_min: bad });
    assert.equal(resolve(res.given, {}).tool_group_min, 4);
    assert.equal(res.invalid.length, 1);
  }
});
