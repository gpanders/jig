/** Panes side by side ("row") or stacked ("column"), optionally with relative weights. */
export type SplitNode = { split: Direction; children: Node[]; sizes?: number[] };
export type Node = { pane: number } | SplitNode;

export type Direction = "row" | "column";

/** A part of a tab, in fractions of the tab's size. */
export interface Frame {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** Where a pane goes in the area that the tabs share. */
export interface Place {
  frame: Frame;
  visible: boolean;
  /** Whether the pane is alone in its tab. */
  alone: boolean;
}

/** The line after child `index` of `node`. `frame` is the frame of `node`. */
export interface Divider {
  node: SplitNode;
  index: number;
  x: number;
  y: number;
  frame: Frame;
}

export interface Tab {
  root: Node;
  focused: number;
  /** Whether the focused pane fills the tab. */
  zoomed: boolean;
}

/** Tabs of panes, which the functions here change in place. A pane is a number. */
export interface Layout {
  tabs: Tab[];
  current: number;
}

export function single(pane: number): Layout {
  return { tabs: [{ root: { pane }, focused: pane, zoomed: false }], current: 0 };
}

/** The panes of a tree, in order. */
export function panesOf(node: Node): number[] {
  return "pane" in node ? [node.pane] : node.children.flatMap(panesOf);
}

/** The panes of every tab, in order. */
export function layoutPanes(layout: Layout): number[] {
  return layout.tabs.flatMap((tab) => panesOf(tab.root));
}

export function tabOf(layout: Layout, pane: number) {
  return layout.tabs.findIndex((tab) => panesOf(tab.root).includes(pane));
}

/** Puts `added` after `pane` in `direction`, and focuses it. */
export function split(layout: Layout, pane: number, direction: Direction, added: number) {
  const index = tabOf(layout, pane);
  if (index < 0) return;
  const tab = layout.tabs[index];
  tab.root = insert(tab.root, pane, direction, added);
  tab.focused = added;
  tab.zoomed = false;
  layout.current = index;
}

function insert(node: Node, pane: number, direction: Direction, added: number): Node {
  if ("pane" in node) return node.pane === pane ? { split: direction, children: [node, { pane: added }] } : node;
  const at = node.children.findIndex((child) => "pane" in child && child.pane === pane);
  if (at >= 0 && node.split === direction) {
    node.children.splice(at + 1, 0, { pane: added });
    if (node.sizes && node.sizes.length === node.children.length - 1) {
      const half = node.sizes[at] / 2;
      node.sizes.splice(at, 1, half, half);
    }
    return node;
  }
  node.children = node.children.map((child) => insert(child, pane, direction, added));
  return node;
}

/** Where a tree's panes and dividers go. */
export function frames(root: Node): { panes: Map<number, Frame>; dividers: Divider[] } {
  const panes = new Map<number, Frame>();
  const dividers: Divider[] = [];
  const walk = (node: Node, frame: Frame) => {
    if ("pane" in node) {
      panes.set(node.pane, frame);
      return;
    }
    const weights = weightsOf(node);
    const total = weights.reduce((a, b) => a + b, 0);
    let { x, y } = frame;
    node.children.forEach((child, index) => {
      const share = weights[index] / total;
      if (index > 0) dividers.push({ node, index: index - 1, x, y, frame });
      if (node.split === "row") {
        walk(child, { x, y, w: frame.w * share, h: frame.h });
        x += frame.w * share;
      } else {
        walk(child, { x, y, w: frame.w, h: frame.h * share });
        y += frame.h * share;
      }
    });
  };
  walk(root, { x: 0, y: 0, w: 1, h: 1 });
  return { panes, dividers };
}

/** Where each pane goes. `zoom` zooms every tab. */
export function placesOf(layout: Layout, zoom = false): Map<number, Place> {
  const places = new Map<number, Place>();
  layout.tabs.forEach((tab, index) => {
    const { panes } = frames(tab.root);
    for (const [id, frame] of panes) {
      const zoomed = zoom || tab.zoomed;
      const full = zoomed && tab.focused === id;
      places.set(id, {
        frame: full ? { x: 0, y: 0, w: 1, h: 1 } : frame,
        visible: index === layout.current && (full || !zoomed),
        alone: panes.size === 1,
      });
    }
  });
  return places;
}

/** Returns the positive relative weights of `node`'s children. */
export function weightsOf(node: SplitNode): number[] {
  if (node.sizes && node.sizes.length === node.children.length) return node.sizes;
  return node.children.map(() => 1);
}

/**
 * Shifts weight `delta` from child `index + 1` to child `index` within `node`,
 * keeping their combined weight constant and clamping each side to `minShare`.
 */
export function resizeSplit(node: SplitNode, index: number, delta: number, minShare: number, base?: readonly number[]) {
  if (index < 0 || index + 1 >= node.children.length) return;
  const current = base && base.length === node.children.length ? [...base] : [...weightsOf(node)];
  const pair = current[index] + current[index + 1];
  const floor = Math.min(Math.max(minShare, 1e-6), pair / 2);
  const left = Math.min(Math.max(current[index] + delta, floor), pair - floor);
  current[index] = left;
  current[index + 1] = pair - left;
  node.sizes = current;
}

/** Resets `node`'s children back to equal shares. */
export function resetSplit(node: SplitNode) {
  delete node.sizes;
}

/**
 * Closes `pane`, and its tab when it is the tab's last pane. Returns the
 * closed panes, or none for the last pane of the last tab.
 */
export function close(layout: Layout, pane: number): number[] {
  const index = tabOf(layout, pane);
  if (index < 0) return [];
  const tab = layout.tabs[index];
  const order = panesOf(tab.root);
  const at = order.indexOf(pane);
  const root = without(tab.root, pane);
  if (!root) return closeTab(layout, index);
  tab.root = root;
  if (tab.focused === pane) tab.focused = order[at - 1] ?? order[at + 1];
  if (panesOf(root).length === 1) tab.zoomed = false;
  return [pane];
}

function without(node: Node, pane: number): Node | null {
  if ("pane" in node) return node.pane === pane ? null : node;
  const prevSizes = node.sizes && node.sizes.length === node.children.length ? node.sizes : null;
  const children: Node[] = [];
  const sizes: number[] = [];
  let hasCustomSizes = prevSizes != null;
  for (let i = 0; i < node.children.length; i++) {
    const child = node.children[i];
    const slotWeight = prevSizes ? prevSizes[i] : 1;
    const kept = without(child, pane);
    if (!kept) continue;
    if ("split" in kept && kept.split === node.split) {
      if (kept.sizes) hasCustomSizes = true;
      const inner = weightsOf(kept);
      const innerSum = inner.reduce((a, b) => a + b, 0);
      for (let j = 0; j < kept.children.length; j++) {
        children.push(kept.children[j]);
        sizes.push((inner[j] / innerSum) * slotWeight);
      }
    } else {
      children.push(kept);
      sizes.push(slotWeight);
    }
  }
  if (children.length <= 1) return children[0] ?? null;
  node.children = children;
  if (hasCustomSizes) node.sizes = sizes;
  else delete node.sizes;
  return node;
}

/**
 * Closes the tab at `index`, and returns its panes, unless it is the last tab.
 * Closing the current tab shows the tab before it.
 */
export function closeTab(layout: Layout, index: number): number[] {
  if (layout.tabs.length <= 1 || !layout.tabs[index]) return [];
  const [tab] = layout.tabs.splice(index, 1);
  if (index <= layout.current) layout.current = Math.max(layout.current - 1, 0);
  return panesOf(tab.root);
}

/** Opens a tab with `pane` after the current tab. */
export function newTab(layout: Layout, pane: number) {
  layout.tabs.splice(layout.current + 1, 0, { root: { pane }, focused: pane, zoomed: false });
  layout.current += 1;
}

export function nextTab(layout: Layout, step: number) {
  const count = layout.tabs.length;
  layout.current = (layout.current + step + count) % count;
}

/** Moves the tab at `from` to `to`, keeping `layout.current` on the same tab. */
export function moveTab(layout: Layout, from: number, to: number): boolean {
  const count = layout.tabs.length;
  if (from === to || from < 0 || to < 0 || from >= count || to >= count) return false;
  const [tab] = layout.tabs.splice(from, 1);
  layout.tabs.splice(to, 0, tab);
  if (layout.current === from) layout.current = to;
  else if (from < layout.current && layout.current <= to) layout.current -= 1;
  else if (to <= layout.current && layout.current < from) layout.current += 1;
  return true;
}

/** Focuses `pane` and shows its tab. */
export function focus(layout: Layout, pane: number) {
  const index = tabOf(layout, pane);
  if (index < 0) return;
  layout.current = index;
  layout.tabs[index].focused = pane;
}

/** Moves the focus `step` panes on in the current tab. */
export function focusNext(layout: Layout, step: number) {
  const tab = layout.tabs[layout.current];
  const order = panesOf(tab.root);
  const at = order.indexOf(tab.focused);
  tab.focused = order[(at + step + order.length) % order.length];
}

export function zoom(layout: Layout) {
  const tab = layout.tabs[layout.current];
  tab.zoomed = !tab.zoomed;
}

/** Whether `value` is a layout, such as one read back from storage. */
export function isLayout(value: unknown): value is Layout {
  if (!value || typeof value !== "object") return false;
  const layout = value as Layout;
  const isNode = (node: unknown): node is Node => {
    if (!node || typeof node !== "object") return false;
    const candidate = node as Record<string, unknown>;
    if ("pane" in candidate) return Number.isInteger(candidate.pane);
    const sizesValid =
      candidate.sizes === undefined
      || (Array.isArray(candidate.sizes)
        && Array.isArray(candidate.children)
        && candidate.sizes.length === candidate.children.length
        && candidate.sizes.every((s) => typeof s === "number" && Number.isFinite(s) && s > 0));
    return (
      (candidate.split === "row" || candidate.split === "column")
      && Array.isArray(candidate.children)
      && candidate.children.length > 0
      && candidate.children.every(isNode)
      && sizesValid
    );
  };
  if (
    !Array.isArray(layout.tabs)
    || layout.tabs.length === 0
    || !Number.isInteger(layout.current)
    || layout.current < 0
    || layout.current >= layout.tabs.length
  ) return false;
  const seen = new Set<number>();
  for (const tab of layout.tabs) {
    if (!tab || typeof tab !== "object" || typeof tab.zoomed !== "boolean" || !isNode(tab.root)) return false;
    const panes = panesOf(tab.root);
    if (!panes.includes(tab.focused)) return false;
    for (const id of panes) {
      if (seen.has(id)) return false;
      seen.add(id);
    }
  }
  return true;
}

/** Renames each pane of `layout` by `rename`. */
export function renamePanes(layout: Layout, rename: (pane: number) => number) {
  const walk = (node: Node): Node => {
    if ("pane" in node) return { pane: rename(node.pane) };
    const next: SplitNode = { split: node.split, children: node.children.map(walk) };
    if (node.sizes) next.sizes = [...node.sizes];
    return next;
  };
  for (const tab of layout.tabs) {
    tab.root = walk(tab.root);
    tab.focused = rename(tab.focused);
  }
}
