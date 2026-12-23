import assert from "node:assert/strict";
import { test } from "node:test";
import type { Part } from "$protocol";
import { Folds, partTree } from "../src/parts.svelte.ts";

const title = (text: string) => ({ text, runs: [{ start: 0, len: text.length }] });
const plain = (text: string) => ({ "text/plain": text });

test("partTree nests each part under the last part with a lower level", () => {
  const parts: Part[] = [
    { title: title("src"), fold: "expanded", bundle: {} },
    { title: title("a"), id: "a", level: 1, bundle: plain("a") },
    { level: 2, bundle: plain("note") },
    { title: title("b"), level: 1, bundle: plain("b") },
    { title: title("docs"), bundle: plain("d") },
  ];
  const tree = partTree(parts);
  assert.deepEqual(tree.map((node) => node.part.title?.text), ["src", "docs"]);
  assert.deepEqual(tree[0].children.map((node) => node.part.title?.text), ["a", "b"]);
  assert.equal(tree[0].children[0].children[0].part.bundle["text/plain"], "note");
});

test("a part folds only with a fold, a title and something to hide", () => {
  const [empty, bare, full, group] = partTree([
    { title: title("empty"), fold: "collapsed", bundle: {} },
    { title: title("bare"), bundle: plain("x") },
    { title: title("full"), fold: "collapsed", bundle: plain("x") },
    { title: title("group"), fold: "expanded", bundle: {} },
    { level: 1, bundle: plain("x") },
  ]);
  assert.deepEqual([empty, bare, full, group].map((node) => node.foldable), [false, false, true, true]);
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
    { id: "x", title: title("x"), bundle: {} },
    { id: "f", title: title("f"), fold: "collapsed", level: 1, bundle: plain("1") },
    { id: "y", title: title("y"), bundle: {} },
    { id: "f", title: title("f"), fold: "collapsed", level: 1, bundle: plain("2") },
  ]);
  const folds = new Folds();
  folds.set(tree[0].children[0], true);
  assert.equal(folds.isOpen(tree[1].children[0]), false);
});
