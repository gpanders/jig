import assert from "node:assert/strict";
import { test } from "node:test";
import {
  close,
  closeTab,
  focus,
  focusNext,
  frames,
  isLayout,
  move,
  moveTab,
  newTab,
  nextTab,
  panesOf,
  placesOf,
  renamePanes,
  resetSplit,
  resizeSplit,
  single,
  split,
  weightsOf,
  zoom,
} from "../src/layout.ts";
import type { Layout, SplitNode } from "../src/layout.ts";

function shape(layout: Layout) {
  return layout.tabs.map((tab) => tab.root);
}

test("a split puts the new pane beside the pane and focuses it", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  assert.deepEqual(shape(layout), [{ split: "row", children: [{ pane: 1 }, { pane: 2 }] }]);
  assert.equal(layout.tabs[0].focused, 2);
});

test("a split in the same direction adds an equal sibling", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  split(layout, 1, "row", 3);
  assert.deepEqual(shape(layout), [{ split: "row", children: [{ pane: 1 }, { pane: 3 }, { pane: 2 }] }]);
});

test("a split in the other direction nests", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  split(layout, 2, "column", 3);
  assert.deepEqual(shape(layout), [{
    split: "row",
    children: [{ pane: 1 }, { split: "column", children: [{ pane: 2 }, { pane: 3 }] }],
  }]);
});

test("closing a pane gives its space to its siblings and focuses a neighbor", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  split(layout, 2, "column", 3);
  assert.deepEqual(close(layout, 3), [3]);
  assert.deepEqual(shape(layout), [{ split: "row", children: [{ pane: 1 }, { pane: 2 }] }]);
  assert.equal(layout.tabs[0].focused, 2);
  close(layout, 1);
  assert.deepEqual(shape(layout), [{ pane: 2 }]);
});

test("closing a nested split's last sibling merges it into its parent", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  split(layout, 2, "column", 3);
  split(layout, 3, "row", 4);
  close(layout, 2);
  assert.deepEqual(shape(layout), [{ split: "row", children: [{ pane: 1 }, { pane: 3 }, { pane: 4 }] }]);
});

test("the last pane of the last tab does not close", () => {
  const layout = single(1);
  assert.deepEqual(close(layout, 1), []);
  assert.deepEqual(shape(layout), [{ pane: 1 }]);
});

test("closing a tab's last pane closes the tab", () => {
  const layout = single(1);
  newTab(layout, 2);
  assert.equal(layout.current, 1);
  assert.deepEqual(close(layout, 2), [2]);
  assert.equal(layout.tabs.length, 1);
  assert.equal(layout.current, 0);
});

test("zoom toggles and a split ends it", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  zoom(layout);
  assert.equal(layout.tabs[0].zoomed, true);
  zoom(layout);
  assert.equal(layout.tabs[0].zoomed, false);
  zoom(layout);
  split(layout, 2, "column", 3);
  assert.equal(layout.tabs[0].zoomed, false);
});

test("focus moves through the current tab's panes in order", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  split(layout, 2, "column", 3);
  focus(layout, 1);
  focusNext(layout, 1);
  assert.equal(layout.tabs[0].focused, 2);
  focusNext(layout, 1);
  focusNext(layout, 1);
  assert.equal(layout.tabs[0].focused, 1);
  focusNext(layout, -1);
  assert.equal(layout.tabs[0].focused, 3);
});

test("each tab keeps its own splits and focus", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  newTab(layout, 3);
  split(layout, 3, "column", 4);
  focus(layout, 1);
  assert.equal(layout.current, 0);
  assert.equal(layout.tabs[0].focused, 1);
  assert.equal(layout.tabs[1].focused, 4);
  nextTab(layout, 1);
  assert.equal(layout.current, 1);
  nextTab(layout, 1);
  assert.equal(layout.current, 0);
  assert.deepEqual(panesOf(layout.tabs[1].root), [3, 4]);
});

test("a new tab goes after the current one", () => {
  const layout = single(1);
  newTab(layout, 2);
  nextTab(layout, -1);
  newTab(layout, 3);
  assert.deepEqual(layout.tabs.map((tab) => tab.focused), [1, 3, 2]);
  assert.equal(layout.current, 1);
});

test("closing a tab returns its panes", () => {
  const layout = single(1);
  newTab(layout, 2);
  split(layout, 2, "row", 3);
  assert.deepEqual(closeTab(layout, 1), [2, 3]);
  assert.equal(layout.tabs.length, 1);
  assert.deepEqual(closeTab(layout, 0), []);
});

test("closing the current tab shows the tab before it", () => {
  const layout = single(1);
  newTab(layout, 2);
  newTab(layout, 3);
  layout.current = 1;
  closeTab(layout, 1);
  assert.equal(layout.current, 0);
  assert.deepEqual(panesOf(layout.tabs[layout.current].root), [1]);
});

test("closing a pane keeps the nodes that remain", () => {
  const layout = single(1);
  split(layout, 1, "row", 3);
  split(layout, 1, "column", 2);
  split(layout, 1, "column", 5);
  const root = layout.tabs[0].root;
  const column = "split" in root ? root.children[0] : root;
  close(layout, 1);
  assert.equal(layout.tabs[0].root, root);
  assert.equal("split" in root && root.children[0], column);
  assert.deepEqual(panesOf(root), [5, 2, 3]);
});

test("isLayout rejects malformed or duplicate-pane layouts", () => {
  assert.equal(isLayout(null), false);
  assert.equal(isLayout({ tabs: [{ root: null, focused: 1, zoomed: false }], current: 0 }), false);
  assert.equal(isLayout({ tabs: [{ root: { split: "row", children: [] }, focused: 1, zoomed: false }], current: 0 }), false);
  assert.equal(isLayout({ tabs: [{ root: { pane: 1 }, focused: 1, zoomed: "no" }], current: 0 }), false);
  assert.equal(
    isLayout({
      tabs: [
        { root: { pane: 1 }, focused: 1, zoomed: false },
        { root: { pane: 1 }, focused: 1, zoomed: false },
      ],
      current: 0,
    }),
    false,
  );
  assert.equal(isLayout(single(1)), true);
  assert.equal(
    isLayout({
      tabs: [{ root: { split: "row", children: [{ pane: 1 }, { pane: 2 }], sizes: [2, 1] }, focused: 1, zoomed: false }],
      current: 0,
    }),
    true,
  );
  assert.equal(
    isLayout({
      tabs: [{ root: { split: "row", children: [{ pane: 1 }, { pane: 2 }], sizes: [1] }, focused: 1, zoomed: false }],
      current: 0,
    }),
    false,
  );
  assert.equal(
    isLayout({
      tabs: [{ root: { split: "row", children: [{ pane: 1 }, { pane: 2 }], sizes: [1, 0] }, focused: 1, zoomed: false }],
      current: 0,
    }),
    false,
  );
});

test("resizeSplit adjusts adjacent weights within bounds and resetSplit equalizes them", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  split(layout, 2, "row", 3);
  const root = layout.tabs[0].root as SplitNode;
  assert.deepEqual(weightsOf(root), [1, 1, 1]);

  resizeSplit(root, 0, 0.5, 0.2);
  assert.deepEqual(root.sizes, [1.5, 0.5, 1]);

  resizeSplit(root, 0, 5, 0.2);
  assert.ok(Math.abs(root.sizes![0] - 1.8) < 1e-9);
  assert.ok(Math.abs(root.sizes![1] - 0.2) < 1e-9);
  assert.equal(root.sizes![2], 1);

  resetSplit(root);
  assert.equal(root.sizes, undefined);
  assert.deepEqual(weightsOf(root), [1, 1, 1]);
});

test("splitting, closing, flattening, and renaming panes preserve custom split weights", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  const root = layout.tabs[0].root as SplitNode;
  resizeSplit(root, 0, 0.4, 0.1);
  assert.ok(Math.abs(root.sizes![0] - 1.4) < 1e-9);
  assert.ok(Math.abs(root.sizes![1] - 0.6) < 1e-9);

  split(layout, 2, "row", 3);
  assert.equal(root.sizes!.length, 3);
  assert.ok(Math.abs(root.sizes![0] - 1.4) < 1e-9);
  assert.ok(Math.abs(root.sizes![1] - 0.3) < 1e-9);
  assert.ok(Math.abs(root.sizes![2] - 0.3) < 1e-9);

  close(layout, 3);
  assert.equal(root.sizes!.length, 2);
  assert.ok(Math.abs(root.sizes![0] - 1.4) < 1e-9);
  assert.ok(Math.abs(root.sizes![1] - 0.3) < 1e-9);

  split(layout, 2, "column", 4);
  split(layout, 4, "row", 5);
  const innerRow = (root.children[1] as SplitNode).children[1] as SplitNode;
  resizeSplit(innerRow, 0, 0.5, 0.1);
  close(layout, 2);
  assert.equal(root.children.length, 3);
  assert.equal(root.sizes!.length, 3);
  assert.ok(Math.abs(root.sizes![0] - 1.4) < 1e-9);
  assert.ok(Math.abs(root.sizes![1] + root.sizes![2] - 0.3) < 1e-9);
  assert.ok(Math.abs(root.sizes![1] / root.sizes![2] - 3) < 1e-9);

  renamePanes(layout, (id) => id + 10);
  const renamed = layout.tabs[0].root as SplitNode;
  assert.deepEqual(renamed.sizes, root.sizes);
});

test("moveTab reorders tabs and keeps current pointing to the same tab", () => {
  const layout = single(1);
  newTab(layout, 2);
  newTab(layout, 3);
  newTab(layout, 4);
  layout.current = 1;

  assert.equal(moveTab(layout, 1, 3), true);
  assert.deepEqual(layout.tabs.map((tab) => tab.focused), [1, 3, 4, 2]);
  assert.equal(layout.current, 3);

  assert.equal(moveTab(layout, 3, 0), true);
  assert.deepEqual(layout.tabs.map((tab) => tab.focused), [2, 1, 3, 4]);
  assert.equal(layout.current, 0);

  // Moving another tab across current shifts current to keep the same tab active.
  layout.current = 1;
  assert.equal(moveTab(layout, 0, 2), true);
  assert.deepEqual(layout.tabs.map((tab) => tab.focused), [1, 3, 2, 4]);
  assert.equal(layout.current, 0);

  assert.equal(moveTab(layout, 3, 0), true);
  assert.deepEqual(layout.tabs.map((tab) => tab.focused), [4, 1, 3, 2]);
  assert.equal(layout.current, 1);

  assert.equal(moveTab(layout, 1, 1), false);
  assert.equal(moveTab(layout, -1, 0), false);
  assert.equal(moveTab(layout, 0, 9), false);
});

/** Tab 1 shows pane 1 beside 2 over 3, tab 2 shows 4 beside 5, and tab 3 shows 6. */
function threeTabs(): Layout {
  const layout = single(1);
  split(layout, 1, "row", 2);
  split(layout, 2, "column", 3);
  newTab(layout, 4);
  split(layout, 4, "row", 5);
  newTab(layout, 6);
  layout.current = 0;
  return layout;
}

test("a pane moves to any side of another pane", () => {
  for (const [side, expected] of [
    ["left", { split: "row", children: [{ pane: 3 }, { pane: 1 }, { pane: 2 }] }],
    ["right", { split: "row", children: [{ pane: 1 }, { pane: 3 }, { pane: 2 }] }],
    ["top", { split: "row", children: [{ split: "column", children: [{ pane: 3 }, { pane: 1 }] }, { pane: 2 }] }],
    ["bottom", { split: "row", children: [{ split: "column", children: [{ pane: 1 }, { pane: 3 }] }, { pane: 2 }] }],
  ] as const) {
    const layout = threeTabs();
    assert.equal(move(layout, { pane: 3 }, { pane: 1, side }), true);
    assert.deepEqual(layout.tabs[0].root, expected);
    assert.equal(layout.tabs[0].focused, 3);
    assert.equal(layout.tabs.length, 3);
  }
});

test("a pane moved to the tab bar gets a tab there", () => {
  const layout = threeTabs();
  move(layout, { pane: 2 }, { tab: 2 });
  assert.deepEqual(layout.tabs.map((tab) => panesOf(tab.root)), [[1, 3], [4, 5], [2], [6]]);
  assert.equal(layout.current, 2);
  assert.equal(layout.tabs[0].focused, 3);
});

test("a tab closes when its last pane moves away", () => {
  const layout = threeTabs();
  move(layout, { pane: 6 }, { pane: 5, side: "right" });
  assert.deepEqual(layout.tabs.map((tab) => panesOf(tab.root)), [[1, 2, 3], [4, 5, 6]]);
  assert.equal(layout.current, 1);
});

test("a tab moves beside a pane with its splits", () => {
  const layout = threeTabs();
  const [first] = layout.tabs;
  move(layout, { tab: 1 }, { pane: 1, side: "bottom" });
  assert.equal(layout.tabs[0], first);
  assert.deepEqual(first.root, {
    split: "row",
    children: [
      { split: "column", children: [{ pane: 1 }, { split: "row", children: [{ pane: 4 }, { pane: 5 }] }] },
      { split: "column", children: [{ pane: 2 }, { pane: 3 }] },
    ],
  });
  assert.equal(first.focused, 5);
  assert.equal(layout.tabs.length, 2);
  move(layout, { tab: 0 }, { pane: 6, side: "left" });
  assert.deepEqual(layout.tabs.map((tab) => panesOf(tab.root)), [[1, 4, 5, 2, 3, 6]]);
  assert.equal(layout.current, 0);
});

test("a tab moved in its split's direction joins the split", () => {
  const layout = threeTabs();
  move(layout, { tab: 1 }, { pane: 1, side: "right" });
  assert.deepEqual(layout.tabs[0].root, {
    split: "row",
    children: [{ pane: 1 }, { pane: 4 }, { pane: 5 }, { split: "column", children: [{ pane: 2 }, { pane: 3 }] }],
  });
});

test("a tab moves along the tab bar", () => {
  const layout = threeTabs();
  const [first, second, third] = layout.tabs;
  move(layout, { tab: 0 }, { tab: 3 });
  assert.deepEqual(layout.tabs, [second, third, first]);
  assert.equal(layout.current, 2);
  move(layout, { tab: 1 }, { tab: 0 });
  assert.deepEqual(layout.tabs, [third, second, first]);
  assert.equal(layout.current, 0);
});

test("two panes swap places and keep their sizes", () => {
  const layout = threeTabs();
  const root = layout.tabs[0].root as SplitNode;
  root.sizes = [3, 1];
  move(layout, { pane: 1 }, { swap: 3 });
  assert.deepEqual(layout.tabs[0].root, {
    split: "row",
    children: [{ pane: 3 }, { split: "column", children: [{ pane: 2 }, { pane: 1 }] }],
    sizes: [3, 1],
  });
  assert.equal(layout.tabs[0].focused, 1);
});

test("a move beside a pane keeps custom sizes", () => {
  const layout = threeTabs();
  (layout.tabs[0].root as SplitNode).sizes = [3, 1];
  move(layout, { pane: 6 }, { pane: 1, side: "left" });
  assert.deepEqual((layout.tabs[0].root as SplitNode).sizes, [1.5, 1.5, 1]);
});

test("a pane that no tab shows can move in", () => {
  const layout = threeTabs();
  move(layout, { pane: 9 }, { pane: 6, side: "top" });
  assert.deepEqual(layout.tabs.map((tab) => panesOf(tab.root)), [[1, 2, 3], [4, 5], [9, 6]]);
  assert.equal(layout.current, 2);
});

test("a move onto itself or a missing pane changes nothing", () => {
  const layout = threeTabs();
  const before = structuredClone(layout);
  assert.equal(move(layout, { pane: 1 }, { pane: 1, side: "left" }), false);
  assert.equal(move(layout, { pane: 1 }, { swap: 1 }), false);
  assert.equal(move(layout, { pane: 1 }, { pane: 42, side: "left" }), false);
  assert.equal(move(layout, { tab: 0 }, { pane: 2, side: "left" }), false);
  assert.equal(move(layout, { tab: 9 }, { tab: 0 }), false);
  assert.deepEqual(layout, before);
});

test("frames place panes and dividers by weight", () => {
  const layout = threeTabs();
  const root = layout.tabs[0].root as SplitNode;
  root.sizes = [3, 1];
  const { panes, dividers } = frames(root);
  assert.deepEqual([...panes], [
    [1, { x: 0, y: 0, w: 0.75, h: 1 }],
    [2, { x: 0.75, y: 0, w: 0.25, h: 0.5 }],
    [3, { x: 0.75, y: 0.5, w: 0.25, h: 0.5 }],
  ]);
  assert.deepEqual(dividers.map(({ node, index, x, y }) => [node === root, index, x, y]), [
    [true, 0, 0.75, 0],
    [false, 0, 0.75, 0.5],
  ]);
});

test("places hide other tabs and the panes behind a zoomed one", () => {
  const layout = threeTabs();
  const visible = (zoom?: boolean) => [...placesOf(layout, zoom)].filter(([, place]) => place.visible).map(([id]) => id);
  assert.deepEqual(visible(), [1, 2, 3]);
  assert.equal(placesOf(layout).get(1)!.alone, false);
  assert.equal(placesOf(layout).get(6)!.alone, true);
  assert.deepEqual(visible(true), [3]);
  zoom(layout);
  assert.deepEqual(visible(), [3]);
  assert.deepEqual(placesOf(layout).get(3)!.frame, { x: 0, y: 0, w: 1, h: 1 });
});

test("a move past the last tab goes to the end and shows the new tab", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  assert.equal(move(layout, { pane: 1 }, { tab: 5 }), true);
  assert.deepEqual(layout.tabs.map((tab) => panesOf(tab.root)), [[2], [1]]);
  assert.equal(layout.current, 1);
});

test("a tab stays zoomed when a pane behind the zoomed one moves away", () => {
  const layout = single(1);
  split(layout, 1, "row", 2);
  split(layout, 2, "row", 3);
  zoom(layout);
  move(layout, { pane: 1 }, { tab: 1 });
  assert.equal(layout.tabs[0].zoomed, true);
  move(layout, { pane: 3 }, { tab: 2 });
  assert.equal(layout.tabs[0].zoomed, false);
});
