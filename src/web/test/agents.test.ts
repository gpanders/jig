import assert from "node:assert/strict";
import { test } from "node:test";
import { type AgentTurn, idleTurn } from "../src/live.ts";
import type { Agent } from "$protocol";
import {
  MAX_FINISHED_AGENTS,
  partitionAgents,
  partitionPickerAgents,
  visibleFinishedAgents,
} from "../src/sidebar/agents.ts";

const running: AgentTurn = { ...idleTurn, started_ms: 1 };

function makeAgent(num: number, parent = "s1"): Agent {
  return {
    id: `s1/${num}`,
    parent,
    call_id: `call-${num}`,
    name: "default",
    title: `Task ${num}`,
    cwd: "/work",
    model: "test/m",
    level: null,
    hidden: false,
  };
}

function runsOf(runs: Record<string, AgentTurn>): (id: string) => AgentTurn {
  return (id) => runs[id] ?? idleTurn;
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

test("separates hidden agents unless one is viewed", () => {
  const agents = [
    makeAgent(1),
    { ...makeAgent(2), hidden: true },
    { ...makeAgent(3, "s1/2"), hidden: true },
    { ...makeAgent(4), hidden: true },
  ];
  const runs = runsOf({ "s1/4": running });
  const unviewed = partitionAgents(agents, "s1", null, new Set(), runs);
  assert.deepEqual(unviewed.active, []);
  assert.deepEqual(unviewed.finished.map((row) => row.agent.id), ["s1/1"]);
  assert.deepEqual(unviewed.hidden.map((row) => [row.agent.id, row.depth]), [["s1/4", 1], ["s1/2", 1], ["s1/3", 2]]);
  const viewed = partitionAgents(agents, "s1", "s1/3", new Set(), runs);
  assert.deepEqual(viewed.active.map((row) => row.agent.id), ["s1/2", "s1/3"]);
  assert.deepEqual(viewed.hidden.map((row) => row.agent.id), ["s1/4"]);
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
    "s1/2": { ...idleTurn, waiting: "Waiting for input" },
    "s1/3": { ...idleTurn, retry: { attempt: 1, max_attempts: 3, next_attempt_ms: 500, reason: "429", compaction: false } },
    "s1/4": { ...idleTurn, failure: "boom" },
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

test("partitionPickerAgents orders urgent active agents and root ahead of newest-first finished children", () => {
  const root: Agent = {
    id: "s1",
    parent: null,
    call_id: "",
    name: "default",
    title: "Main",
    cwd: "/work",
    model: "test/m",
    level: null,
  };
  const agents = [
    root,
    makeAgent(1),
    makeAgent(2),
    makeAgent(3),
    makeAgent(4),
    { ...makeAgent(5), hidden: true },
  ];
  const runs = runsOf({
    "s1/2": { ...idleTurn, started_ms: 200 },
    "s1/3": { ...idleTurn, waiting: "Allow?" },
  });
  const { active, finished, hidden } = partitionPickerAgents(agents, "s1", "s1", new Set(), runs);
  assert.deepEqual(active.map((a) => a.id), ["s1/3", "s1/2", "s1"]);
  assert.deepEqual(finished.map((a) => a.id), ["s1/4", "s1/1"]);
  assert.deepEqual(hidden.map((a) => a.id), ["s1/5"]);
});
