import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { explore, group, layout, Machine, node } from "../src/lib/machine.ts";
import * as notes from "../src/lib/notes.ts";

const module = new WebAssembly.Module(readFileSync(new URL("../../zig-out/review/agent.wasm", import.meta.url)));

function run(machine: Machine, steps: [string, string[]][]) {
  for (const [label, commands] of steps) {
    const step = machine.step(machine.events.indexOf(label));
    assert.ok(step, `${label} is accepted`);
    assert.deepEqual(step.commands, commands, label);
  }
}

test("an interrupt while the run_start hooks run ends the run and gives the prompts back", () => {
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
  run(machine, [["hooks_ran.start", ["run.add_events", "run.check_model"]]]);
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
  const graph = explore(machine, 2000);
  const names = (described: Record<string, string>) => Object.keys(described).toSorted();
  assert.deepEqual(names(notes.states), graph.nodes.toSorted());
  assert.deepEqual(names(notes.events), [...new Set(machine.events.map(group))].toSorted());
  assert.deepEqual(names(notes.commands), graph.commands.toSorted());
});
