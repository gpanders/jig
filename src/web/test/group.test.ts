import assert from "node:assert/strict";
import { test } from "node:test";
import { partitionToolGroup, toolLabel } from "../src/transcript/group.ts";
import type { Tool } from "../src/transcript/model.svelte.ts";

function fakeTool(id: string, name: string, state: Tool["state"] = "done"): Tool {
  return {
    kind: "tool",
    call: { id, parent: null, name, summary: { text: "", runs: [] }, body: [] },
    state,
  } as unknown as Tool;
}

test("partitionToolGroup separates failed and running calls onto their own rows and groups done runs", () => {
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
      ["group", ["1", "2"]],
      ["single", "3"],
      ["single", "4"],
      ["single", "5"],
      ["group", ["6", "7"]],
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

test("active groups roll after five results and include failures on settlement", () => {
  const calls = Array.from({ length: 7 }, (_, i) => fakeTool(String(i), "read", i === 3 ? "failed" : "done"));
  const rows = (n: number, active = true) => partitionToolGroup(calls.slice(0, n), active)
    .map(s => s.kind === "group" ? s.calls.length : s.tool.call.id);
  assert.deepEqual(rows(4), ["0", "1", "2", "3"]);
  assert.deepEqual(rows(5), [3, "3", "4"]);
  assert.deepEqual(rows(7), [3, "3", "4", "5", "6"]);
  assert.deepEqual(rows(7, false), [7]);
  calls[3].open = true;
  assert.deepEqual(rows(7, false), [3, "3", 3]);
});

test("an active group keeps failures visible until settlement", () => {
  const calls = Array.from({ length: 6 }, (_, i) => fakeTool(String(i), "db.search", "failed"));
  assert.equal(partitionToolGroup(calls, true).length, 6);
  const settled = partitionToolGroup(calls, false);
  assert.equal(settled.length, 1);
  assert.equal(settled[0].kind, "group");
  assert.equal(partitionToolGroup(calls.slice(0, 1), false)[0].kind, "single");
});

test("an active group pops out calls whose background job failed and folds them on settlement", () => {
  const calls = Array.from({ length: 6 }, (_, i) => fakeTool(String(i), "bash", "done"));
  const failedIds = new Set(["2"]);
  const isFailed = (tool: Tool) => tool.state === "failed" || failedIds.has(tool.call.id);
  const rows = (active: boolean) => partitionToolGroup(calls, active, isFailed)
    .map(s => s.kind === "group" ? s.calls.length : s.tool.call.id);
  assert.deepEqual(rows(true), [2, "2", "3", "4", "5"]);
  assert.deepEqual(rows(false), [6]);
});
