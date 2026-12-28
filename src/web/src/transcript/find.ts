import type { SearchHit, SearchKind } from "../search.svelte.ts";
import { bestMatch, matchStarts } from "../matches.ts";
import type { Item, Tool } from "./model.svelte.ts";

/** The kinds of search match that `item` can hold. */
export function kindsOf(item: Item): SearchKind[] {
  switch (item.kind) {
    case "user": return item.from ? ["post"] : ["user_message"];
    case "assistant": return ["reply"];
    case "thinking": return ["thinking"];
    case "post": return ["post"];
    case "divider": return ["compaction"];
    case "tool": case "group": return ["tool_call", "tool_result"];
    default: return [];
  }
}

/** The calls from the top level down to the call `id`, or null when it is not loaded. */
function pathTo(id: string, calls: Tool[]): Tool[] | null {
  for (const call of calls) {
    if (call.call.call_id === id) return [call];
    const below = pathTo(id, call.children);
    if (below) return [call, ...below];
  }
  return null;
}

/** Opens the item that holds `hit` and returns it, or null when it is not loaded. */
export function openItem(items: Item[], hit: SearchHit): Item | null {
  if (hit.call_id) {
    for (const item of items) {
      if (item.kind !== "tool" && item.kind !== "group") continue;
      const path = pathTo(hit.call_id, item.kind === "tool" ? [item] : item.calls);
      if (!path) continue;
      path[0].groupOpen = true;
      for (const call of path) call.open = true;
      return path.at(-1)!;
    }
    return null;
  }
  const item = items.find((entry) => "id" in entry && entry.id === hit.id && kindsOf(entry).includes(hit.kind));
  if (item && "open" in item) item.open = true;
  return item ?? null;
}

/** The text in `element`, and the ranges where it matches `query`. */
export function textMatches(element: Element, query: string) {
  const nodes: { node: Text; at: number }[] = [];
  let text = "";
  const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
  while (walker.nextNode()) {
    const node = walker.currentNode as Text;
    if (!node.data) continue;
    nodes.push({ node, at: text.length });
    text += node.data;
  }
  const starts = matchStarts(text, query);
  let first = 0;
  const ranges = starts.map((start) => {
    const end = start + query.length;
    while (first + 1 < nodes.length && nodes[first + 1].at <= start) first += 1;
    let last = first;
    while (last + 1 < nodes.length && nodes[last + 1].at < end) last += 1;
    const range = document.createRange();
    range.setStart(nodes[first].node, start - nodes[first].at);
    range.setEnd(nodes[last].node, end - nodes[last].at);
    return range;
  });
  return { text, starts, ranges };
}

/** The range of `hit` in `element`. `later` is as in `bestMatch`. */
export function rangeOf(element: Element, query: string, hit: SearchHit, later: number): Range | undefined {
  const { text, starts, ranges } = textMatches(element, query);
  const around = { before: hit.snippet?.before ?? "", after: hit.snippet?.after ?? "" };
  return ranges[bestMatch(text, starts, query.length, around, later)];
}
