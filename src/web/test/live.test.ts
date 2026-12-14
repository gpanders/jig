import assert from "node:assert/strict";
import { test } from "node:test";
import { agentHint, agentState, highestProgramState, idleRun, liveOf, programStatusOf, stateLabel } from "../src/live.ts";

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
  const agent = { id: "s/1", parent: "s/0", call_id: "c", name: "child", title: "", cwd: "/", model: "m", level: null };
  assert.equal(agentHint(agent, idleRun), "s/1 · idle");
  assert.equal(agentHint({ ...agent, parent: "" }, idleRun, true), "main · idle with jobs running");
  assert.equal(agentHint(agent, reading), "s/1 · running · Reading");
});

test("programStatusOf maps live state and unread replies with blocked > working > error > done > idle", () => {
  assert.deepEqual(programStatusOf(null, false), { state: "idle", activity: null });
  assert.deepEqual(programStatusOf({ state: "idle", activity: null }, false), { state: "idle", activity: null });
  assert.deepEqual(programStatusOf({ state: "idle", activity: null }, true), { state: "done", activity: null });
  assert.deepEqual(programStatusOf(null, true), { state: "done", activity: null });
  assert.deepEqual(programStatusOf({ state: "error", activity: "boom" }, true), { state: "error", activity: "boom" });
  assert.deepEqual(programStatusOf({ state: "working", activity: "Reading" }, true), { state: "working", activity: "Reading" });
  assert.deepEqual(programStatusOf({ state: "blocked", activity: "Review" }, true), { state: "blocked", activity: "Review" });

  assert.equal(highestProgramState(["idle", "idle"]), "idle");
  assert.equal(highestProgramState(["idle", "done"]), "done");
  assert.equal(highestProgramState(["done", "error"]), "error");
  assert.equal(highestProgramState(["error", "working"]), "working");
  assert.equal(highestProgramState(["working", "blocked"]), "blocked");
});
