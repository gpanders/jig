import assert from "node:assert/strict";
import { test } from "node:test";
import { type AgentRun, idleRun } from "../src/live.ts";
import type { Agent } from "../src/protocol.ts";
import { MAX_FINISHED_AGENTS, partitionAgents, visibleFinishedAgents } from "../src/sidebar/agents.ts";

const running: AgentRun = { ...idleRun, started_ms: 1 };

function makeAgent(num: number, parent = "s1"): Agent {
  return {
    id: `s1/${num}`,
    parent,
    call: `call-${num}`,
    name: "default",
    title: `Task ${num}`,
    cwd: "/work",
    model: "test/m",
    level: null,
    calls: 0,
    active_ms: 0,
  };
}

function runsOf(runs: Record<string, AgentRun>): (id: string) => AgentRun {
  return (id) => runs[id] ?? idleRun;
}

test("separates active children from quiescent finished children", () => {
  const agents = [
    makeAgent(1, "s1"),
    makeAgent(2, "s1"),
    makeAgent(3, "s1"),
  ];
  const { active, finished } = partitionAgents(agents, "s1", null, new Set(), runsOf({ "s1/2": running }));
  assert.deepEqual(active.map((r) => r.agent.id), ["s1/2"]);
  assert.deepEqual(finished.map((r) => r.agent.id), ["s1/3", "s1/1"]);
});

test("treats busy, blocked, retrying, failed, and currently viewed children as active", () => {
  const agents = [
    makeAgent(1, "s1"),
    makeAgent(2, "s1"),
    makeAgent(3, "s1"),
    makeAgent(4, "s1"),
    makeAgent(5, "s1"),
    makeAgent(6, "s1"),
  ];
  const runs = runsOf({
    "s1/2": { ...idleRun, waiting: "Waiting for input" },
    "s1/3": { ...idleRun, retry: { attempt: 1, max_attempts: 3, next_attempt_ms: 500, reason: "429", compaction: false } },
    "s1/4": { ...idleRun, failure: "boom" },
  });
  const { active, finished } = partitionAgents(agents, "s1", "s1/5", new Set(["s1/1"]), runs);
  assert.deepEqual(active.map((r) => r.agent.id), ["s1/1", "s1/2", "s1/3", "s1/4", "s1/5"]);
  assert.deepEqual(finished.map((r) => r.agent.id), ["s1/6"]);
});

test("keeps a quiescent parent in active when its grandchild is active", () => {
  const agents = [
    makeAgent(1, "s1"),
    makeAgent(2, "s1/1"),
    makeAgent(3, "s1/1"),
  ];
  const { active, finished } = partitionAgents(agents, "s1", null, new Set(), runsOf({ "s1/2": running }));
  assert.deepEqual(active.map((r) => [r.agent.id, r.depth]), [["s1/1", 1], ["s1/2", 2]]);
  assert.deepEqual(finished.map((r) => [r.agent.id, r.depth]), [["s1/3", 2]]);
});

test("orders finished children newest first by agent number, keeping grandchildren under their parent", () => {
  const agents = [
    makeAgent(1, "s1"),
    makeAgent(2, "s1"),
    makeAgent(10, "s1"),
    makeAgent(11, "s1/2"),
    makeAgent(12, "s1/2"),
  ];
  const { finished } = partitionAgents(agents, "s1", null, new Set(), runsOf({}));
  assert.deepEqual(finished.map((r) => [r.agent.id, r.depth]), [
    ["s1/10", 1],
    ["s1/2", 1],
    ["s1/12", 2],
    ["s1/11", 2],
    ["s1/1", 1],
  ]);
});

test("paginates finished agents to MAX_FINISHED_AGENTS until expanded", () => {
  const agents = Array.from({ length: MAX_FINISHED_AGENTS + 3 }, (_, i) => makeAgent(i + 1, "s1"));
  const { finished } = partitionAgents(agents, "s1", null, new Set(), runsOf({}));
  const collapsed = visibleFinishedAgents(finished, false);
  assert.equal(collapsed.shown.length, MAX_FINISHED_AGENTS);
  assert.equal(collapsed.hidden, 3);
  assert.equal(collapsed.shown[0].agent.id, `s1/${MAX_FINISHED_AGENTS + 3}`);

  const expanded = visibleFinishedAgents(finished, true);
  assert.equal(expanded.shown.length, MAX_FINISHED_AGENTS + 3);
  assert.equal(expanded.hidden, 0);
});
