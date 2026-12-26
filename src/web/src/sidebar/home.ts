import type { SessionEntry } from "$proxy";
import type { ProgramState } from "../live.ts";

export interface HomeSection {
  title: string;
  /** The project that the section lists, or null for a section that spans projects. */
  project: string | null;
  entries: SessionEntry[];
}

interface Grouping {
  stateOf: (entry: SessionEntry) => ProgramState;
  isLoaded: (entry: SessionEntry) => boolean;
  projectOf: (entry: SessionEntry) => string;
  pinned: ReadonlySet<string>;
  pinnedProjects: ReadonlySet<string>;
}

/**
 * Groups sessions for the phone's session list. Sessions that need the user, work, or are pinned come first, then one
 * section for each project. A section lists its loaded sessions first, then its unloaded ones, each with the latest
 * change first. Projects list the latest change first.
 */
export function homeSections(
  entries: readonly SessionEntry[],
  { stateOf, isLoaded, projectOf, pinned, pinnedProjects }: Grouping,
): HomeSection[] {
  const section = (title: string, project: string | null = null): HomeSection => ({ title, project, entries: [] });
  const [blocked, working, kept] = [section("Needs you"), section("Working"), section("Pinned")];
  const projects = new Map<string, HomeSection>();
  const newest = [...entries].sort((a, b) => b.mtime_ms - a.mtime_ms || (a.id < b.id ? 1 : -1));
  for (const entry of newest) {
    const project = projectOf(entry);
    const own = projects.get(project) ?? section(project, project);
    projects.set(project, own);
    const state = stateOf(entry);
    const target = state === "blocked" ? blocked : state === "working" ? working : pinned.has(entry.id) ? kept : own;
    target.entries.push(entry);
  }
  const isPinned = ([project]: [string, HomeSection]) => pinnedProjects.has(project);
  const byProject = [...projects].sort((a, b) => Number(isPinned(b)) - Number(isPinned(a))).map(([, own]) => own);
  const sections = [blocked, working, kept, ...byProject].filter((section) => section.entries.length > 0);
  for (const { entries } of sections) entries.sort((a, b) => Number(isLoaded(b)) - Number(isLoaded(a)));
  return sections;
}
