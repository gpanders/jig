import assert from "node:assert/strict";
import { test } from "node:test";
import { agentHint, agentState, liveOf, stateLabel } from "../src/live.ts";

const idle = { state: "quiescent" as const, run: null, activity: null, blocked: null, retry: null, failure: null };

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

test("an agent's state is waiting, running, failed, or the state of its status", () => {
  assert.equal(agentState(idle), "quiescent");
  assert.equal(agentState({ ...idle, state: "idle" }), "idle");
  assert.equal(agentState({ ...idle, state: "running", run: { started_ms: 1 } }), "running");
  assert.equal(agentState({ ...idle, state: "running", run: { started_ms: 1 }, blocked: "permission" }), "waiting");
  assert.equal(agentState({ ...idle, failure: "overloaded" }), "failed");
});

test("a quiescent agent shows as idle, and an idle one as idle with jobs running", () => {
  assert.equal(stateLabel("quiescent"), "idle");
  assert.equal(stateLabel("idle"), "idle with jobs running");
  assert.equal(stateLabel("running"), "running");
});

test("an agent's hint names it and shows its state and activity", () => {
  const agent = { id: "s/1", parent: "s/0", call: "c", name: "child", title: "", cwd: "/", model: "m", level: null };
  assert.equal(agentHint({ ...agent, status: idle }), "s/1 · idle");
  assert.equal(agentHint({ ...agent, parent: "", status: { ...idle, state: "idle" } }), "main · idle with jobs running");
  assert.equal(
    agentHint({ ...agent, status: { ...idle, run: { started_ms: 1 }, activity: { text: "Reading", progress: null } } }),
    "s/1 · running · Reading",
  );
});
