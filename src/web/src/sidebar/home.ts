import type { SessionEntry } from "$proxy";
import type { ProgramState } from "../live.ts";

export interface HomeSection {
  title: string;
  entries: SessionEntry[];
}

/** Groups sessions for the phone's session list, each group with the latest change first. */
export function homeSections(
  entries: readonly SessionEntry[],
  stateOf: (entry: SessionEntry) => ProgramState,
  pinned: ReadonlySet<string>,
): HomeSection[] {
  const sections: HomeSection[] = ["Needs you", "Working", "Pinned", "Recent"].map((title) => ({ title, entries: [] }));
  const [blocked, working, kept, recent] = sections;
  const newest = [...entries].sort((a, b) => b.mtime_ms - a.mtime_ms || (a.id < b.id ? 1 : -1));
  for (const entry of newest) {
    const state = stateOf(entry);
    const section = state === "blocked" ? blocked : state === "working" ? working : pinned.has(entry.id) ? kept : recent;
    section.entries.push(entry);
  }
  return sections.filter((section) => section.entries.length > 0);
}
