import { rootId } from "./ids.ts";

/** Matches listed together. `at` holds their indexes in transcript order. */
export interface MatchGroup {
  agent: string | null;
  at: number[];
}

/** Puts matches, which arrive latest first, in transcript order. The agent with the latest match is last. */
export function arrange(hits: readonly { agent: string }[], byAgent: boolean): MatchGroup[] {
  const groups = new Map<string | null, number[]>();
  hits.forEach((hit, index) => {
    const agent = byAgent ? rootId(hit.agent) : null;
    const at = groups.get(agent);
    if (at) at.push(index);
    else groups.set(agent, [index]);
  });
  return [...groups].map(([agent, at]) => ({ agent, at: at.reverse() })).reverse();
}

/** The offsets of `query` in `text`, in either case. */
export function matchStarts(text: string, query: string): number[] {
  if (!query) return [];
  const pattern = new RegExp(query.replace(/[\\^$.*+?()[\]{}|]/g, "\\$&"), "gi");
  return Array.from(text.matchAll(pattern), (match) => match.index);
}

const AROUND = 200;
const letters = (text: string) => text.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "");

function commonStart(a: string, b: string) {
  let length = 0;
  while (length < a.length && length < b.length && a[length] === b[length]) length += 1;
  return length;
}

function commonEnd(a: string, b: string) {
  let length = 0;
  while (length < a.length && length < b.length && a.at(-1 - length) === b.at(-1 - length)) length += 1;
  return length;
}

/**
 * The index in `starts` of the match whose surroundings are closest to
 * `around`, or -1 without matches. Markup is ignored. `later` is the number of
 * matches with the same surroundings that follow it.
 */
export function bestMatch(
  text: string, starts: number[], length: number, around: { before: string; after: string }, later: number,
): number {
  const before = letters(around.before);
  const after = letters(around.after);
  let most = -1;
  let best: number[] = [];
  starts.forEach((start, index) => {
    const end = start + length;
    const score = commonEnd(letters(text.slice(Math.max(0, start - AROUND), start)), before)
      + commonStart(letters(text.slice(end, end + AROUND)), after);
    if (score > most) best = [];
    if (score >= most) best.push(index);
    most = Math.max(most, score);
  });
  return best.at(-1 - Math.min(later, best.length - 1)) ?? -1;
}
