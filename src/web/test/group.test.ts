import assert from "node:assert/strict";
import { test } from "node:test";
import { partitionToolGroup } from "../src/transcript/group.ts";
import type { Tool } from "../src/transcript/model.svelte.ts";

function fakeTool(id: string, name: string, state: Tool["state"] = "done", held = "none"): Tool {
  return {
    kind: "tool",
    call: { id, parent: null, name, summary: { text: "", runs: [] }, body: [] },
    state,
    held,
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
  ];
  const segments = partitionToolGroup(calls, (tool) => tool.state !== "done");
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

test("partitionToolGroup keeps a run of done calls in one group", () => {
  const calls = [fakeTool("1", "edit"), fakeTool("2", "edit"), fakeTool("3", "read")];
  const segments = partitionToolGroup(calls, (tool) => tool.state !== "done");
  assert.equal(segments.length, 1);
  assert.equal(segments[0].kind, "group");
  if (segments[0].kind === "group") {
    assert.deepEqual(segments[0].calls.map((c) => c.call.id), ["1", "2", "3"]);
  }
});

test("partitionToolGroup leaves out calls that wait for the show delay", () => {
  const calls = [fakeTool("1", "read"), fakeTool("2", "read", "done", "hidden"), fakeTool("3", "read")];
  const segments = partitionToolGroup(calls, (tool) => tool.state !== "done");
  assert.deepEqual(
    segments.map((s) => (s.kind === "single" ? ["single", s.key] : ["group", s.calls.map((c) => c.call.id)])),
    [["group", ["1", "3"]]],
  );
  assert.deepEqual(
    partitionToolGroup([fakeTool("4", "read", "done", "hidden")], (tool) => tool.state !== "done"),
    [],
  );
});
