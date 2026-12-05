/** Panes side by side ("row") or stacked ("column"), each with an equal share. */
export type Node = { pane: number } | { split: Direction; children: Node[] };

export type Direction = "row" | "column";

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
    return node;
  }
  node.children = node.children.map((child) => insert(child, pane, direction, added));
  return node;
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
  const children: Node[] = [];
  for (const child of node.children) {
    const kept = without(child, pane);
    if (!kept) continue;
    if ("split" in kept && kept.split === node.split) children.push(...kept.children);
    else children.push(kept);
  }
  if (children.length <= 1) return children[0] ?? null;
  node.children = children;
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
    return (
      (candidate.split === "row" || candidate.split === "column")
      && Array.isArray(candidate.children)
      && candidate.children.length > 0
      && candidate.children.every(isNode)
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
  const walk = (node: Node): Node =>
    "pane" in node ? { pane: rename(node.pane) } : { split: node.split, children: node.children.map(walk) };
  for (const tab of layout.tabs) {
    tab.root = walk(tab.root);
    tab.focused = rename(tab.focused);
  }
}
