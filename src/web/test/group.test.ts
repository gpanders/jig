import assert from "node:assert/strict";
import { test } from "node:test";
import { partitionToolGroup } from "../src/transcript/group.ts";
import type { Tool } from "../src/transcript/model.svelte.ts";

function fakeTool(id: string, name: string, failed = false, held = "none"): Tool {
  return {
    kind: "tool",
    call: { id, parent: null, name, summary: { text: "", runs: [] }, body: [] },
    state: failed ? "failed" : "done",
    held,
  } as unknown as Tool;
}

test("partitionToolGroup separates failed calls onto their own rows and groups non-failed runs", () => {
  const calls = [
    fakeTool("1", "read"),
    fakeTool("2", "edit"),
    fakeTool("3", "edit", true),
    fakeTool("4", "bash"),
    fakeTool("5", "read", true),
    fakeTool("6", "read"),
    fakeTool("7", "read"),
  ];
  const segments = partitionToolGroup(calls, (tool) => tool.state === "failed");
  assert.deepEqual(
    segments.map((s) => (s.kind === "single" ? ["single", s.key] : ["group", s.calls.map((c) => c.call.id)])),
    [
      ["group", ["1", "2"]],
      ["single", "3"],
      ["single", "4"],
      ["single", "5"],
      ["group", ["6", "7"]],
    ],
  );
});

test("partitionToolGroup keeps a run of non-failed calls in one group", () => {
  const calls = [fakeTool("1", "edit"), fakeTool("2", "edit"), fakeTool("3", "read")];
  const segments = partitionToolGroup(calls, (tool) => tool.state === "failed");
  assert.equal(segments.length, 1);
  assert.equal(segments[0].kind, "group");
  if (segments[0].kind === "group") {
    assert.deepEqual(segments[0].calls.map((c) => c.call.id), ["1", "2", "3"]);
  }
});

test("partitionToolGroup leaves out calls that wait for the show delay", () => {
  const calls = [fakeTool("1", "read"), fakeTool("2", "read", false, "hidden"), fakeTool("3", "read")];
  const segments = partitionToolGroup(calls, (tool) => tool.state === "failed");
  assert.deepEqual(
    segments.map((s) => (s.kind === "single" ? ["single", s.key] : ["group", s.calls.map((c) => c.call.id)])),
    [["group", ["1", "3"]]],
  );
  assert.deepEqual(
    partitionToolGroup([fakeTool("4", "read", false, "hidden")], (tool) => tool.state === "failed"),
    [],
  );
});
