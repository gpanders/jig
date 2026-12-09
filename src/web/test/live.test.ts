import assert from "node:assert/strict";
import { test } from "node:test";
import { agentHint, agentState, idleRun, liveOf, stateLabel } from "../src/live.ts";

const running = { ...idleRun, started_ms: 1 };
const reading = { ...running, activity: { text: "Reading", progress: null } };

test("an agent's run gives its sidebar state and activity", () => {
  assert.deepEqual(liveOf(idleRun), { state: "idle", activity: null });
  assert.deepEqual(liveOf(reading), { state: "working", activity: "Reading" });
  assert.deepEqual(liveOf({ ...reading, waiting: "Waiting for review" }), { state: "blocked", activity: "Waiting for review" });
  assert.deepEqual(liveOf({ ...idleRun, failure: "overloaded" }), { state: "error", activity: "overloaded" });
});

test("an agent's state is waiting, running, failed, jobs, or idle", () => {
  assert.equal(agentState(idleRun), "idle");
  assert.equal(agentState(idleRun, true), "jobs");
  assert.equal(agentState(running), "running");
  assert.equal(agentState({ ...running, waiting: "Waiting for review" }), "waiting");
  assert.equal(agentState({ ...idleRun, failure: "overloaded" }), "failed");
});

test("an idle agent with running jobs shows as idle with jobs running", () => {
  assert.equal(stateLabel("idle"), "idle");
  assert.equal(stateLabel("jobs"), "idle with jobs running");
  assert.equal(stateLabel("running"), "running");
});

test("an agent's hint names it and shows its state and activity", () => {
  const agent = { id: "s/1", parent: "s/0", call: "c", name: "child", title: "", cwd: "/", model: "m", level: null, calls: 0, active_ms: 0 };
  assert.equal(agentHint(agent, idleRun), "s/1 · idle");
  assert.equal(agentHint({ ...agent, parent: "" }, idleRun, true), "main · idle with jobs running");
  assert.equal(agentHint(agent, reading), "s/1 · running · Reading");
});
