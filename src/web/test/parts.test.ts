import assert from "node:assert/strict";
import { mock, test } from "node:test";
import type { Part } from "$protocol";
import { Connection } from "../src/connection.svelte.ts";
import { Pane } from "../src/pane.svelte.ts";
import { Folds, Tabs, partTree } from "../src/parts.svelte.ts";
import { toast } from "../src/toast.svelte.ts";

const title = (text: string) => ({ text, runs: [{ start: 0, len: text.length }] });
const plain = (text: string) => ({ "text/plain": text });

test("partTree walks recursive parts and computes nested keys", () => {
  const parts: Part[] = [
    {
      title: title("src"),
      fold: "expanded",
      bundle: {},
      parts: [
        {
          title: title("a"),
          id: "a",
          bundle: plain("a"),
          parts: [{ bundle: plain("note") }],
        },
        { title: title("b"), bundle: plain("b") },
      ],
    },
    { title: title("docs"), bundle: plain("d") },
  ];
  const tree = partTree(parts);
  assert.deepEqual(tree.map((node) => node.part.title?.text), ["src", "docs"]);
  assert.deepEqual(tree[0].children.map((node) => node.part.title?.text), ["a", "b"]);
  assert.equal(tree[0].children[0].children[0].part.bundle["text/plain"], "note");
});

test("a part folds only with a fold, a title and something to hide", () => {
  const [empty, bare, full, group, deferred] = partTree([
    { title: title("empty"), fold: "collapsed", bundle: {} },
    { title: title("bare"), bundle: plain("x") },
    { title: title("full"), fold: "collapsed", bundle: plain("x") },
    { title: title("group"), fold: "expanded", bundle: {}, parts: [{ bundle: plain("x") }] },
    { title: title("deferred"), fold: "collapsed", bundle: {}, deferred: { id: "c1", mime: "text/csv", bytes: 3 } },
  ]);
  assert.deepEqual([empty, bare, full, group, deferred].map((node) => node.foldable), [false, false, true, true, true]);
});

test("the user's choice wins over the fold of later updates while the part stays", () => {
  const body = (fold: "collapsed" | "expanded", ...ids: string[]): Part[] =>
    ids.map((id) => ({ id, title: title(id), fold, bundle: plain(id) }));
  const folds = new Folds();
  const find = (parts: Part[], id: string) => partTree(parts).find((node) => node.part.id === id)!;

  const first = body("collapsed", "a", "b");
  assert.equal(folds.isOpen(find(first, "a")), false);
  folds.set(find(first, "a"), true);

  const moved = body("collapsed", "new", "b", "a");
  folds.retain(moved);
  assert.equal(folds.isOpen(find(moved, "a")), true);
  assert.equal(folds.isOpen(find(moved, "new")), false);
  assert.equal(folds.isOpen(find(body("expanded", "b"), "b")), true);

  folds.retain(body("collapsed", "b"));
  folds.retain(first);
  assert.equal(folds.isOpen(find(first, "a")), false);
});

test("equal ids under different parents have separate folds", () => {
  const tree = partTree([
    {
      id: "x",
      title: title("x"),
      bundle: {},
      parts: [{ id: "f", title: title("f"), fold: "collapsed", bundle: plain("1") }],
    },
    {
      id: "y",
      title: title("y"),
      bundle: {},
      parts: [{ id: "f", title: title("f"), fold: "collapsed", bundle: plain("2") }],
    },
  ]);
  const folds = new Folds();
  folds.set(tree[0].children[0], true);
  assert.equal(folds.isOpen(tree[1].children[0]), false);
});

test("partTree preserves part actions and Pane.runPartAction sends action_run and surfaces errors", async () => {
  const parts: Part[] = [
    {
      title: title("Card"),
      actions: [{ name: "card.open", label: "Open", icon: "eye", args: { id: 9 } }],
      bundle: plain("body"),
    },
    {
      actions: [{ name: "card.retry" }],
      bundle: {},
    },
  ];
  const tree = partTree(parts);
  assert.equal(tree.length, 2);
  assert.deepEqual(tree[0].part.actions, [{ name: "card.open", label: "Open", icon: "eye", args: { id: 9 } }]);
  assert.deepEqual(tree[1].part.actions, [{ name: "card.retry" }]);

  const sent: Array<{ method: string; params: unknown; onDone?: (result: unknown, error?: { code: string; message: string }) => unknown }> = [];
  const conn = new Connection((method, params, onDone) => {
    sent.push({ method, params, onDone: onDone as (result: unknown, error?: { code: string; message: string }) => unknown });
    return 0;
  }, { panes: () => [], focused: () => undefined });
  conn.connecting = "s1";
  const pane = new Pane(conn, "s1/2");

  const p1 = pane.runPartAction("card.open", { id: 9 });
  assert.equal(sent.length, 1);
  assert.equal(sent[0].method, "action_run");
  assert.deepEqual(sent[0].params, { agent: "s1/2", name: "card.open", args: { id: 9 } });
  sent[0].onDone?.(null);
    const ok1 = await p1;
    assert.equal(ok1, true);

  const p2 = pane.runPartAction("card.retry");
  assert.equal(sent.length, 2);
  assert.deepEqual(sent[1].params, { agent: "s1/2", name: "card.retry" });
  mock.timers.enable({ apis: ["setTimeout"] });
  try {
    const handled = sent[1].onDone?.(undefined, { code: "action_failed", message: "boom" });
    const ok2 = await p2;
    assert.equal(ok2, false);
    assert.equal(handled, true);
    assert.equal(toast.current?.kind, "err");
    assert.equal(toast.current?.text, "boom");
  } finally {
    mock.timers.runAll();
    mock.timers.reset();
  }
});

test("Tabs tracks active tab across updates, falls back when removed, and disables folding on direct tab children", () => {
  const first: Part[] = [
    {
      id: "tabs",
      layout: "tabs",
      bundle: {},
      parts: [
        {
          id: "overview",
          title: title("Overview"),
          fold: "collapsed",
          bundle: plain("ov"),
          parts: [{ id: "notes", title: title("Notes"), fold: "collapsed", bundle: plain("n") }],
        },
        { id: "arch", title: title("Architecture"), bundle: plain("svg") },
        { id: "logs", title: title("Logs"), bundle: plain("log") },
      ],
    },
  ];
  const tree1 = partTree(first);
  const container = tree1[0];
  assert.equal(container.children[0].foldable, false);
  assert.equal(container.children[0].children[0].foldable, true);

  const tabs = new Tabs();
  assert.equal(tabs.active(container.key, container.children)?.part.id, "overview");

  tabs.select(container.key, container.children[1].key);
  assert.equal(tabs.active(container.key, container.children)?.part.id, "arch");

  const reordered: Part[] = [
    {
      id: "tabs",
      layout: "tabs",
      bundle: {},
      parts: [
        { id: "logs", title: title("Logs"), bundle: plain("log") },
        { id: "arch", title: title("Architecture"), bundle: plain("svg-v2") },
      ],
    },
  ];
  tabs.retain(reordered);
  const tree2 = partTree(reordered);
  assert.equal(tabs.active(tree2[0].key, tree2[0].children)?.part.id, "arch");

  const withoutArch: Part[] = [
    {
      id: "tabs",
      layout: "tabs",
      bundle: {},
      parts: [{ id: "logs", title: title("Logs"), bundle: plain("log") }],
    },
  ];
  tabs.retain(withoutArch);
  const tree3 = partTree(withoutArch);
  assert.equal(tabs.active(tree3[0].key, tree3[0].children)?.part.id, "logs");

  const restored = partTree(reordered);
  assert.equal(tabs.active(restored[0].key, restored[0].children)?.part.id, "logs");
});
