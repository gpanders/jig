import assert from "node:assert/strict";
import { test } from "node:test";
import type { Agent, Status } from "../src/protocol.ts";
import { MAX_FINISHED_AGENTS, partitionAgents, visibleFinishedAgents } from "../src/sidebar/agents.ts";

function idle(): Status {
  return { state: "idle", run: null, activity: null, blocked: null, retry: null, failure: null };
}

function running(): Status {
  return { state: "running", run: { started_ms: 1 }, activity: null, blocked: null, retry: null, failure: null };
}

function makeAgent(num: number, parent = "s1", status: Status = idle()): Agent {
  return {
    id: `s1/${num}`,
    parent,
    call: `call-${num}`,
    name: "default",
    title: `Task ${num}`,
    cwd: "/work",
    status,
    model: "test/m",
    level: null,
  };
}

test("separates active children from quiescent finished children", () => {
  const agents = [
    makeAgent(1, "s1", idle()),
    makeAgent(2, "s1", running()),
    makeAgent(3, "s1", idle()),
  ];
  const { active, finished } = partitionAgents(agents, "s1", null, new Set());
  assert.deepEqual(active.map((r) => r.agent.id), ["s1/2"]);
  assert.deepEqual(finished.map((r) => r.agent.id), ["s1/3", "s1/1"]);
});

test("treats busy, blocked, retrying, failed, and currently viewed children as active", () => {
  const agents = [
    makeAgent(1, "s1", idle()),
    makeAgent(2, "s1", { ...idle(), blocked: "dialog" }),
    makeAgent(3, "s1", { ...idle(), retry: { attempt: 1, limit: 3, delay_ms: 500, reason: "429" } }),
    makeAgent(4, "s1", { ...idle(), failure: "boom" }),
    makeAgent(5, "s1", idle()),
    makeAgent(6, "s1", idle()),
  ];
  const { active, finished } = partitionAgents(agents, "s1", "s1/5", new Set(["s1/1"]));
  assert.deepEqual(active.map((r) => r.agent.id), ["s1/1", "s1/2", "s1/3", "s1/4", "s1/5"]);
  assert.deepEqual(finished.map((r) => r.agent.id), ["s1/6"]);
});

test("keeps a quiescent parent in active when its grandchild is active", () => {
  const agents = [
    makeAgent(1, "s1", idle()),
    makeAgent(2, "s1/1", running()),
    makeAgent(3, "s1/1", idle()),
  ];
  const { active, finished } = partitionAgents(agents, "s1", null, new Set());
  assert.deepEqual(active.map((r) => [r.agent.id, r.depth]), [["s1/1", 1], ["s1/2", 2]]);
  assert.deepEqual(finished.map((r) => [r.agent.id, r.depth]), [["s1/3", 2]]);
});

test("orders finished children newest first by agent number, keeping grandchildren under their parent", () => {
  const agents = [
    makeAgent(1, "s1", idle()),
    makeAgent(2, "s1", idle()),
    makeAgent(10, "s1", idle()),
    makeAgent(11, "s1/2", idle()),
    makeAgent(12, "s1/2", idle()),
  ];
  const { finished } = partitionAgents(agents, "s1", null, new Set());
  assert.deepEqual(finished.map((r) => [r.agent.id, r.depth]), [
    ["s1/10", 1],
    ["s1/2", 1],
    ["s1/12", 2],
    ["s1/11", 2],
    ["s1/1", 1],
  ]);
});

test("paginates finished agents to MAX_FINISHED_AGENTS until expanded", () => {
  const agents = Array.from({ length: MAX_FINISHED_AGENTS + 3 }, (_, i) => makeAgent(i + 1, "s1", idle()));
  const { finished } = partitionAgents(agents, "s1", null, new Set());
  const collapsed = visibleFinishedAgents(finished, false);
  assert.equal(collapsed.shown.length, MAX_FINISHED_AGENTS);
  assert.equal(collapsed.hidden, 3);
  assert.equal(collapsed.shown[0].agent.id, `s1/${MAX_FINISHED_AGENTS + 3}`);

  const expanded = visibleFinishedAgents(finished, true);
  assert.equal(expanded.shown.length, MAX_FINISHED_AGENTS + 3);
  assert.equal(expanded.hidden, 0);
});
