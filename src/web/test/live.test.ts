import assert from "node:assert/strict";
import { test } from "node:test";
import { agentHint, liveOf } from "../src/live.ts";

const idle = { run: null, activity: null, blocked: null, retry: null, failure: null };

test("an agent's status gives its sidebar state and activity", () => {
  assert.deepEqual(liveOf(idle), { state: "idle", activity: null });
  assert.deepEqual(liveOf({ ...idle, run: { started_ms: 1 }, activity: { text: "Reading", progress: null } }), {
    state: "working",
    activity: "Reading",
  });
  assert.deepEqual(liveOf({ ...idle, run: { started_ms: 1 }, blocked: "permission" }), {
    state: "blocked",
    activity: null,
  });
  assert.deepEqual(liveOf({ ...idle, failure: "overloaded" }), { state: "error", activity: "overloaded" });
});

test("an agent's hint names it and shows its state and activity unless it is idle", () => {
  const agent = { id: "s/1", parent: "s/0", call: "c", name: "child", title: "", cwd: "/", model: "m", level: null };
  assert.equal(agentHint({ ...agent, status: idle }), "s/1");
  assert.equal(agentHint({ ...agent, parent: "", status: idle }), "main");
  assert.equal(
    agentHint({ ...agent, status: { ...idle, run: { started_ms: 1 }, activity: { text: "Reading", progress: null } } }),
    "s/1 · Working · Reading",
  );
});
