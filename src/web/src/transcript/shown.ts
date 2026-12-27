import type { Item } from "./model.svelte.ts";

const items = new WeakMap<Element, Item>();

/** Records that `node` shows `item`. */
export function shows(node: Element, item: Item | undefined) {
  if (item) items.set(node, item);
}

/** The transcript item that `node` shows. */
export function itemOf(node: Element): Item | undefined {
  return items.get(node);
}
