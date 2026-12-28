import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { explore, group, layout, Machine, node, normal, record, type Play } from "../src/lib/machine.ts";
import * as notes from "../src/lib/notes.ts";

const module = new WebAssembly.Module(readFileSync(new URL("../generated/agent.wasm", import.meta.url)));

function run(machine: Machine, steps: [string, string[]][]) {
  for (const [label, commands] of steps) {
    const step = machine.step(machine.events.indexOf(label));
    assert.ok(step, `${label} is accepted`);
    assert.deepEqual(step.commands, commands, label);
  }
}

test("an interrupt while the turn_start hooks run ends the turn and gives the prompts back", () => {
  const machine = new Machine(module);
  run(machine, [
    ["prompted 1", ["take_input", "run_hooks start"]],
    ["prompted 1", []],
    ["interrupt stop", []],
    ["hooks_ran.start", ["notice interrupted", "run_hooks end"]],
    ["hooks_ran.end", ["return_prompts", "quiesced"]],
  ]);
  assert.equal(node(machine.agent()), "idle");
});

test("an event that the agent does not accept leaves the agent unchanged", () => {
  const machine = new Machine(module);
  run(machine, [["prompted 1", ["take_input", "run_hooks start"]]]);
  const before = machine.agent();
  assert.equal(machine.step(machine.events.indexOf("hooks_ran.end")), null);
  assert.deepEqual(machine.agent(), before);
  run(machine, [["hooks_ran.start", ["turn.add_events", "turn.check_model"]]]);
});

test("the search reaches every agent state and places every state it reaches", () => {
  const machine = new Machine(module);
  const graph = explore(machine, 300);
  for (const state of machine.states) assert.ok(graph.nodes.some((n) => n === state || n.startsWith(`${state}.`)), state);
  assert.ok(graph.edges.some((e) => e.from === "ending" && e.to === "idle" && e.events.includes("hooks_ran.end")));

  const placed = layout(graph, machine.states);
  assert.deepEqual(Object.keys(placed.places).toSorted(), graph.nodes.toSorted());
  assert.deepEqual(
    machine.states.map((s) => placed.places[s]?.row ?? placed.groups.find((g) => g.name === s)?.top),
    [0, 1, 2, placed.rows - 2, placed.rows - 1],
  );
});

test("the descriptions name exactly the states, events and commands that the search finds", () => {
  const machine = new Machine(module);
  const graph = explore(machine, 3000);
  const names = (described: Record<string, string>) => Object.keys(described).toSorted();
  assert.deepEqual(names(notes.states), graph.nodes.toSorted());
  assert.deepEqual(names(notes.events), [...new Set(machine.events.map(group))].toSorted());
  assert.deepEqual(names(notes.commands), graph.commands.toSorted());
});

function playTurn(machine: Machine, fault?: { at: string; label: string }) {
  const play: Play = { prompted: false, replies: 0 };
  const visited: string[] = [];
  for (let i = 0; i < 100; i++) {
    const state = node(machine.agent());
    visited.push(state);
    let index = normal(machine, play);
    if (fault && state === fault.at) {
      index = machine.events.indexOf(fault.label);
      fault = undefined;
    }

    if (index === null) return visited;
    assert.ok(machine.step(index), `${state}: ${machine.events[index]}`);
    record(play, machine.events[index]);
  }

  assert.fail("the turn did not end");
}

test("a normal turn makes one tool call, then replies and ends idle", () => {
  const visited = playTurn(new Machine(module));
  assert.equal(visited.filter((s) => s === "running.streaming").length, 2);
  assert.ok(visited.includes("running.calling.running"));
  assert.equal(visited.at(-1), "idle");
});

test("a temporary stream error is retried and the turn still ends with a reply", () => {
  const visited = playTurn(new Machine(module), {
    at: "running.streaming",
    label: "turn.streamed.failed {overflow: false, retryable: true}",
  });
  assert.ok(visited.includes("running.retrying"));
  assert.ok(visited.includes("running.calling.running"));
  assert.equal(visited.at(-1), "idle");
});

test("a request that is too long is compacted and sent again", () => {
  const visited = playTurn(new Machine(module), {
    at: "running.streaming",
    label: "turn.streamed.failed {overflow: true, retryable: false}",
  });
  assert.ok(visited.some((s) => s.startsWith("running.compacting")));
  assert.equal(visited.at(-1), "idle");
});

test("every described fault is an event of the machine", () => {
  const machine = new Machine(module);
  for (const label of Object.keys(notes.faults)) assert.ok(machine.events.includes(label), label);
});
