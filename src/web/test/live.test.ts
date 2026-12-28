import assert from "node:assert/strict";
import { test } from "node:test";
import { agentHint, agentState, highestProgramState, idleTurn, liveOf, programStatusOf, stateLabel, statusLine } from "../src/live.ts";

const running = { ...idleTurn, started_ms: 1 };
const reading = { ...running, activity: { text: "Reading", progress: null } };

test("an agent's run gives its sidebar state and activity", () => {
  assert.deepEqual(liveOf(idleTurn), { state: "idle", activity: null, jobs: 0 });
  assert.deepEqual(liveOf(reading, 2), { state: "working", activity: "Reading", jobs: 2 });
  assert.deepEqual(liveOf({ ...reading, waiting: "Waiting for review" }), { state: "blocked", activity: "Waiting for review", jobs: 0 });
  assert.deepEqual(liveOf({ ...idleTurn, failure: "overloaded" }), { state: "error", activity: "overloaded", jobs: 0 });
});

test("an agent's state is waiting, running, failed, jobs, or idle", () => {
  assert.equal(agentState(idleTurn), "idle");
  assert.equal(agentState(idleTurn, true), "jobs");
  assert.equal(agentState(running), "running");
  assert.equal(agentState({ ...running, waiting: "Waiting for review" }), "waiting");
  assert.equal(agentState({ ...idleTurn, failure: "overloaded" }), "failed");
});

test("an idle agent with running jobs shows as idle with jobs running", () => {
  assert.equal(stateLabel("idle"), "idle");
  assert.equal(stateLabel("jobs"), "idle with jobs running");
  assert.equal(stateLabel("running"), "running");
});

test("an agent's hint names it and shows its state and activity", () => {
  const agent = { id: "s/1", parent: "s/0", call_id: "c", name: "child", title: "", cwd: "/", model: "m", level: null };
  assert.equal(agentHint(agent, idleTurn), "s/1 · idle");
  assert.equal(agentHint({ ...agent, parent: "" }, idleTurn, true), "main · idle with jobs running");
  assert.equal(agentHint(agent, reading), "s/1 · running · Reading");
});

test("programStatusOf maps live state and unread replies with blocked > working > error > done > jobs > idle", () => {
  assert.deepEqual(programStatusOf(null, false), { state: "idle", activity: null });
  assert.deepEqual(programStatusOf({ state: "idle", activity: null, jobs: 0 }, false), { state: "idle", activity: null });
  assert.deepEqual(programStatusOf({ state: "idle", activity: null, jobs: 0 }, true), { state: "done", activity: null });
  assert.deepEqual(programStatusOf(null, true), { state: "done", activity: null });
  assert.deepEqual(programStatusOf({ state: "error", activity: "boom", jobs: 1 }, true), { state: "error", activity: "boom" });
  assert.deepEqual(programStatusOf({ state: "working", activity: "Reading", jobs: 1 }, true), { state: "working", activity: "Reading" });
  assert.deepEqual(programStatusOf({ state: "blocked", activity: "Review", jobs: 1 }, true), { state: "blocked", activity: "Review" });
  assert.deepEqual(programStatusOf({ state: "idle", activity: null, jobs: 1 }, false), { state: "jobs", activity: "1 job running" });
  assert.deepEqual(programStatusOf({ state: "idle", activity: null, jobs: 2 }, true), { state: "done", activity: "2 jobs running" });

  assert.equal(highestProgramState(["idle", "idle"]), "idle");
  assert.equal(highestProgramState(["idle", "done"]), "done");
  assert.equal(highestProgramState(["done", "error"]), "error");
  assert.equal(highestProgramState(["error", "working"]), "working");
  assert.equal(highestProgramState(["working", "blocked"]), "blocked");
});

test("statusLine appends elapsed run time to activity, waiting, and fallback working labels", () => {
  const started = 10_000;
  const now = started + 65_000;
  assert.deepEqual(statusLine({ text: "reconnecting", kind: "" }, { ...running, started_ms: started }, true, now), {
    text: "reconnecting",
    kind: "",
  });
  assert.deepEqual(statusLine(null, idleTurn, false, now), { text: "Ready", kind: "" });
  assert.deepEqual(statusLine(null, { ...running, started_ms: started }, true, now), {
    text: "Working · 1m 05s",
    kind: "working",
  });
  assert.deepEqual(statusLine(null, { ...reading, started_ms: started }, true, now), {
    text: "Reading · 1m 05s",
    kind: "working",
  });
  assert.deepEqual(
    statusLine(null, { ...running, started_ms: started, activity: { text: "Compacting", progress: 40 } }, true, now),
    { text: "Compacting 40% · 1m 05s", kind: "working" },
  );
  assert.deepEqual(
    statusLine(null, { ...reading, started_ms: started, waiting: "Waiting for review" }, true, now),
    { text: "Waiting for review · 1m 05s", kind: "blocked" },
  );
  assert.deepEqual(
    statusLine(null, { ...idleTurn, waiting: "Waiting for review" }, false, now),
    { text: "Waiting for review", kind: "blocked" },
  );
  assert.deepEqual(
    statusLine(null, { ...idleTurn, activity: { text: "Loading", progress: null } }, false, now),
    { text: "Loading", kind: "working" },
  );
});
