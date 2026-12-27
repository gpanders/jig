import type { Part } from "$protocol";
import { app } from "../state.svelte.ts";
import { Gap, Group, type Item, type Tool } from "./model.svelte.ts";

/** Entry ids, both inclusive. Without `from`, a page that ends at `to`. */
export interface EntryRange {
  from?: number;
  to: number;
}

/** The entries at the end that always stay loaded. */
const LIVE_IDS = 256;
/** The number of ids after which a run of unloaded items ends. */
const SEGMENT_IDS = 128;
/** The most ids in one gap. */
const GAP_IDS = 1024;
/** The estimated height of one entry, in pixels. */
const ENTRY_PX = 24;
/** The estimated memory for the elements of one item, in bytes. */
const ITEM_BYTES = 4096;

/** The first and last id of an item's entries, or null when an entry has none. */
export function idsOf(item: Item): { from: number; to: number } | null {
  switch (item.kind) {
    case "gap": return item;
    case "notice": return null;
    case "tool": return idsOfCalls([item]);
    case "group": return idsOfCalls(item.calls);
    default: return item.id === null ? null : { from: item.id, to: item.id };
  }
}

function idsOfCalls(calls: Tool[]) {
  let from = Infinity;
  let to = -1;
  for (const call of calls) {
    if (call.id === null) return null;
    from = Math.min(from, call.id);
    to = Math.max(to, call.id, call.resultId ?? -1);
    if (call.children.length === 0) continue;
    const children = idsOfCalls(call.children);
    if (!children) return null;
    from = Math.min(from, children.from);
    to = Math.max(to, children.to);
  }
  return to < 0 ? null : { from, to };
}

/** Gaps for the ids from `from` to `to`, which are `height` pixels high together. */
export function gapsFor(from: number, to: number, height = (to - from + 1) * ENTRY_PX): Gap[] {
  const gaps: Gap[] = [];
  const each = height / (to - from + 1);
  for (let start = from; start <= to;) {
    const end = Math.min(to, start - (start % GAP_IDS) + GAP_IDS - 1);
    gaps.push(new Gap(start, end, (end - start + 1) * each));
    start = end + 1;
  }
  return gaps;
}

/** The part of `gap` from `from` to `to`, or nothing when that is empty. */
export function trimGap(gap: Gap, from: number, to: number): Gap[] {
  if (from > to) return [];
  const part = new Gap(from, to, (gap.height * (to - from + 1)) / (gap.to - gap.from + 1));
  part.failed = gap.failed;
  return [part];
}

/** Whether an item shows nothing and leaves the calls around it in one group. */
function quiet(item: Item) {
  return item.kind === "thinking" && app.options.thinking === "hidden";
}

/** The items with each group replaced by its calls. */
export function ungroup(items: Item[]): Item[] {
  return items.flatMap((item) => (item.kind === "group" ? item.calls : [item]));
}

/** Puts each run of calls without a visible item between them in a group. Keeps existing groups. */
export function regroup(items: Item[]): Item[] {
  const out: Item[] = [];
  const used = new Set<Group>();
  let calls: Tool[] = [];
  let at = 0;
  const finish = () => {
    if (calls.length === 1) calls[0].group = null;
    if (calls.length > 1) {
      const group = calls.find((call) => call.group && !used.has(call.group))?.group ?? new Group();
      used.add(group);
      group.current = false;
      if (calls.length !== group.calls.length || calls.some((call, index) => call !== group.calls[index])) group.calls = calls;
      for (const call of calls) call.group = group;
      out[at] = group;
    }
    calls = [];
  };
  for (const item of items) {
    if (item.kind === "tool") {
      if (calls.length === 0) {
        at = out.length;
        out.push(item);
      }
      calls.push(item);
      continue;
    }
    if (!quiet(item)) finish();
    out.push(item);
  }
  finish();
  return out;
}

export function eachTool(items: Item[], visit: (tool: Tool) => void) {
  const walk = (tool: Tool) => {
    visit(tool);
    tool.children.forEach(walk);
  };
  for (const item of items) {
    if (item.kind === "tool") walk(item);
    else if (item.kind === "group") item.calls.forEach(walk);
  }
}

function partsSize(parts: Part[]): number {
  let total = 0;
  for (const part of parts) {
    for (const value of Object.values(part.bundle ?? {})) {
      total += typeof value === "string" ? value.length : ((value as { text?: string } | null)?.text?.length ?? 0);
    }
    total += partsSize(part.parts ?? []);
  }
  return total;
}

/** About how many bytes `item` holds. */
export function sizeOf(item: Item): number {
  switch (item.kind) {
    case "user": return ITEM_BYTES + item.text.length + item.images.reduce((sum, image) => sum + image.data.length, 0);
    case "assistant": case "thinking": return ITEM_BYTES + item.raw.length;
    case "post": return ITEM_BYTES + item.text.length;
    case "display": return ITEM_BYTES + partsSize(item.parts);
    case "tool": case "group": {
      let total = 0;
      eachTool([item], (tool) => (total += ITEM_BYTES + tool.raw.length + partsSize(tool.body) + partsSize(tool.call.body)));
      return total;
    }
    default: return 0;
  }
}

function lastSeen(item: Item): number {
  if (item.kind === "group") return Math.max(...item.calls.map((call) => call.seen));
  return item.kind === "gap" || item.kind === "notice" ? 0 : item.seen;
}

function staysLoaded(item: Item, keep: Set<Item>): boolean {
  if (item.kind === "gap" || keep.has(item) || !idsOf(item)) return true;
  let running = false;
  eachTool([item], (tool) => (running ||= tool.resultId === null));
  return running;
}

/**
 * Finds the items that showed least recently and whose entries the core can
 * send again, or null when all others must stay. `to` is the last id before
 * the entries that follow them.
 */
export function coldest(items: Item[], keep: Set<Item>) {
  const ranges = items.map(idsOf);
  const next: number[] = Array(items.length + 1).fill(Infinity);
  for (let index = items.length - 1; index >= 0; index -= 1) {
    next[index] = Math.min(ranges[index]?.from ?? Infinity, next[index + 1]);
  }
  const last = ranges.reduce((most, range) => Math.max(most, range?.to ?? 0), 0);

  let found: { index: number; count: number; from: number; to: number; seen: number } | null = null;
  let start = -1;
  let seen = 0;
  let latest = -1;
  items.forEach((item, index) => {
    const whole = next[index] > latest;
    const stays = staysLoaded(item, keep) || Math.max(next[index], ranges[index]?.to ?? 0) >= last - LIVE_IDS;
    if (start >= 0 && whole && (stays || next[index] - next[start] >= SEGMENT_IDS)) {
      if (!found || seen < found.seen) {
        found = { index: start, count: index - start, from: next[start], to: next[index] - 1, seen };
      }
      start = -1;
    }
    if (stays) start = -1;
    else if (start < 0 && whole) {
      start = index;
      seen = 0;
    }
    latest = Math.max(latest, ranges[index]?.to ?? -1);
    seen = Math.max(seen, lastSeen(item));
  });
  return found as { index: number; count: number; from: number; to: number; seen: number } | null;
}
