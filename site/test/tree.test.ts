import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { Tree, type View } from "../src/lib/tree.ts";

const module = new WebAssembly.Module(
  readFileSync(new URL("../../zig-out/review/tree.wasm", import.meta.url)),
);

function agent(view: View, number: number) {
  const found = view.agents.find((a) => a.number === number);
  assert.ok(found, `agent ${number}`);
  return found;
}

test("a parent with a busy child is idle but not quiescent", () => {
  const tree = new Tree(module);
  tree.reset(2, 64);
  tree.prompt(0);
  tree.spawn(0);
  const root = agent(tree.finish(0), 0);
  assert.equal(root.state, "idle");
  assert.equal(root.quiescent, false);
  assert.equal(root.jobs, 1);
});

test("a child that becomes quiescent ends its job and starts a run of its parent", () => {
  const tree = new Tree(module);
  tree.reset(2, 64);
  tree.prompt(0);
  tree.spawn(0);
  tree.finish(0);
  const view = tree.finish(1);
  assert.equal(agent(view, 1).quiescent, true);
  assert.equal(agent(view, 0).jobs, 0);
  assert.equal(agent(view, 0).state, "running");
});

test("a message opens a job only when it goes to a descendant", () => {
  const tree = new Tree(module);
  tree.reset(2, 64);
  tree.prompt(0);
  tree.spawn(0);
  tree.spawn(0);
  tree.finish(0);
  tree.finish(2);
  tree.finish(0);
  assert.equal(agent(tree.message(1, 2), 1).jobs, 0);
  assert.equal(agent(tree.message(0, 2), 0).jobs, 2);
});

test("a stop reaches an idle parent whose jobs run, and the tree becomes quiescent", () => {
  const tree = new Tree(module);
  tree.reset(2, 64);
  tree.prompt(0);
  tree.spawn(0);
  tree.finish(0);
  const view = tree.stop(0);
  assert.deepEqual(view.result, { stopped: [0, 1] });
  for (const each of view.agents) {
    assert.equal(each.quiescent, true);
    assert.equal(each.jobs, 0);
  }
});
