import { SvelteSet } from "svelte/reactivity";
import {
  type AgentTurn,
  highestProgramState,
  type ProgramState,
  type ProgramStatus,
  programStatusOf,
} from "../live.ts";
import type { Agent } from "$protocol";
import { push, setBadge } from "../push.svelte.ts";
import type { LiveStatus, SessionEntry } from "$proxy";

const token = new URLSearchParams(location.search).get("token") ?? "";
/** The number of sessions that a project lists before "Show more". */
export const MAX_PER_PROJECT = 5;

const COLLAPSED_KEY = "jig.web.collapsedProjects";
const PINNED_KEY = "jig.web.pinnedProjects";
const PINNED_SESSIONS_KEY = "jig.web.pinnedSessions";
const ARCHIVED_KEY = "jig.web.archivedSessions";
const SORT_KEY = "jig.web.sidebarSort";

export const sortChoices = ["created", "updated", "name"] as const;
export type SortBy = (typeof sortChoices)[number];

export const sortLabels: Record<SortBy, string> = {
  created: "Created",
  updated: "Updated",
  name: "Name",
};

export const narrow = matchMedia("(max-width: 760px)");

function loadSort(): { by: SortBy; reverse: boolean } {
  try {
    const saved = JSON.parse(localStorage.getItem(SORT_KEY) ?? "{}");
    const by: SortBy = (sortChoices as readonly unknown[]).includes(saved?.by) ? saved.by : "created";
    const reverse = typeof saved?.reverse === "boolean" ? saved.reverse : false;
    return { by, reverse };
  } catch {
    return { by: "created", reverse: false };
  }
}

function saveSort() {
  try {
    localStorage.setItem(SORT_KEY, JSON.stringify({ by: sidebar.sortBy, reverse: sidebar.sortReverse }));
  } catch {}
}

const initialSort = loadSort();

function loadSet(key: string): SvelteSet<string> {
  try {
    const saved = JSON.parse(localStorage.getItem(key) ?? "[]");
    if (Array.isArray(saved)) return new SvelteSet(saved.filter((item): item is string => typeof item === "string"));
  } catch {}
  return new SvelteSet<string>();
}

function saveSet(key: string, values: SvelteSet<string>) {
  try {
    localStorage.setItem(key, JSON.stringify([...values]));
  } catch {}
}

export interface SessionAgentInfo {
  agents: Agent[];
  /** Each busy agent's running job count. */
  busyAgents: ReadonlyMap<string, number>;
  turnOf: (agent: string) => AgentTurn;
}

export const sidebar = $state({
  open: false,
  list: [] as SessionEntry[],
  /** Whether `list` has loaded. */
  listed: false,
  /** Whether `jig web` refused the page's token. */
  refused: false,
  live: {} as Record<string, LiveStatus>,
  liveOverrides: {} as Record<string, LiveStatus>,
  unread: new SvelteSet<string>(),
  cwd: "",
  current: "",
  viewing: null as string | null,
  sessionAgents: {} as Record<string, SessionAgentInfo>,
  agentsClosed: new SvelteSet<string>(),
  filter: "",
  sortBy: initialSort.by,
  sortReverse: initialSort.reverse,
  collapsed: loadSet(COLLAPSED_KEY),
  pinned: loadSet(PINNED_KEY),
  pinnedSessions: loadSet(PINNED_SESSIONS_KEY),
  archived: loadSet(ARCHIVED_KEY),
  showArchived: false,
  expanded: new SvelteSet<string>(),
});

export function markUnread(id: string) {
  if (id) sidebar.unread.add(id);
}

export function markRead(id: string) {
  if (id) sidebar.unread.delete(id);
}

const seen = new Set<string>();

/** Keeps a session read when the status of its finished run arrives. */
export function markSeen(id: string) {
  if (id) seen.add(id);
}

export function clearSessionUnread(sessionId: string) {
  if (!sessionId) return;
  const prefix = `${sessionId}/`;
  for (const key of [...sidebar.unread]) {
    if (key === sessionId || key.startsWith(prefix)) sidebar.unread.delete(key);
  }
}

export function reconcileStatusUnread(
  prev: Record<string, LiveStatus>,
  next: Record<string, LiveStatus>,
  unread: Set<string>,
  isVisible: (id: string) => boolean,
) {
  for (const [id, status] of Object.entries(next)) {
    if (status.state === "working" || status.state === "blocked" || status.state === "error") {
      unread.delete(id);
    } else if (status.state === "idle" && prev[id]?.state === "working") {
      if (!isVisible(id)) unread.add(id);
    }
  }
}

export function setSortBy(by: SortBy) {
  sidebar.sortBy = by;
  saveSort();
}

export function toggleSortReverse() {
  sidebar.sortReverse = !sidebar.sortReverse;
  saveSort();
}

export function archiveSession(id: string) {
  if (!id || sidebar.archived.has(id)) return;
  sidebar.archived.add(id);
  saveSet(ARCHIVED_KEY, sidebar.archived);
}

export function unarchiveSession(id: string) {
  if (!sidebar.archived.has(id)) return;
  sidebar.archived.delete(id);
  saveSet(ARCHIVED_KEY, sidebar.archived);
}

export function togglePinSession(id: string) {
  if (!id) return;
  if (sidebar.pinnedSessions.has(id)) sidebar.pinnedSessions.delete(id);
  else sidebar.pinnedSessions.add(id);
  saveSet(PINNED_SESSIONS_KEY, sidebar.pinnedSessions);
}

export async function unloadSessionApi(id: string): Promise<string | null> {
  const response = await fetch(`/unload?token=${encodeURIComponent(token)}`, {
    method: "POST",
    body: JSON.stringify({ session: id }),
  }).catch(() => null);
  if (!response) return "the proxy is not reachable";
  if (!response.ok) return (await response.text()).trim() || "failed to unload session";
  if (id in sidebar.live) {
    const next = { ...sidebar.live };
    delete next[id];
    sidebar.live = next;
  }
  clearSessionUnread(id);
  sidebar.list = sidebar.list.map((entry) =>
    entry.id === id ? { ...entry, locked: false, live: null, activity: null, jobs: 0 } : entry,
  );
  listSessions();
  return null;
}

export async function deleteSession(id: string): Promise<string | null> {
  const params = new URLSearchParams({ token, session: id });
  const response = await fetch(`/sessions?${params}`, { method: "DELETE" }).catch(() => null);
  if (!response) return "the proxy is not reachable";
  if (!response.ok) return (await response.text()).trim() || "failed to delete session";
  sidebar.list = sidebar.list.filter((entry) => entry.id !== id);
  clearSessionUnread(id);
  unarchiveSession(id);
  if (sidebar.pinnedSessions.delete(id)) saveSet(PINNED_SESSIONS_KEY, sidebar.pinnedSessions);
  listSessions();
  return null;
}

export interface SidebarActions {
  /** Opens the session `id`, a new one in `cwd` for "new", in the focused pane, a split, or a new tab. */
  open(id: string, options?: { cwd?: string; inSplit?: boolean; inTab?: boolean; fromDoubleClick?: boolean }): void | Promise<void>;
  unload(id: string): Promise<boolean>;
  openDirPicker(): void;
  view(id: string | null): void;
  split(id: string | null): void;
  newTab(id: string | null, options?: { fromDoubleClick?: boolean }): void;
  isVisible?(id: string): boolean;
  show(on: boolean): void;
  resize(width: number, done: boolean): void;
  fail(text: string): void;
}

let actions: SidebarActions | null = null;

export function connectSidebar(given: SidebarActions) {
  actions = given;
}

export function act(): SidebarActions {
  if (!actions) throw new Error("the sidebar is not connected");
  return actions;
}

export function toggleProject(project: string) {
  if (sidebar.collapsed.has(project)) sidebar.collapsed.delete(project);
  else sidebar.collapsed.add(project);
  saveSet(COLLAPSED_KEY, sidebar.collapsed);
}

export function expandProject(project: string) {
  if (!project || !sidebar.collapsed.has(project)) return;
  sidebar.collapsed.delete(project);
  saveSet(COLLAPSED_KEY, sidebar.collapsed);
}

export function togglePinProject(project: string) {
  if (!project) return;
  if (sidebar.pinned.has(project)) sidebar.pinned.delete(project);
  else sidebar.pinned.add(project);
  saveSet(PINNED_KEY, sidebar.pinned);
}

async function get(path: string, params: Record<string, string> = {}): Promise<Response | null> {
  const response = await fetch(`${path}?${new URLSearchParams({ token, ...params })}`).catch(() => null);
  if (response?.status === 403) sidebar.refused = true;
  else if (response?.ok && sidebar.refused) location.reload();
  return response?.ok ? response : null;
}

export async function listSessions() {
  if (!sidebar.open || document.hidden) return;
  const response = await get("/sessions", { all: "1" });
  if (!response) return;
  sidebar.list = await response.json();
  sidebar.listed = true;
}

export async function listDirs(path: string): Promise<string[]> {
  const response = await get("/dirs", { path });
  if (!response) return [];
  const data = await response.json().catch(() => null);
  return Array.isArray(data) ? data.filter((item): item is string => typeof item === "string") : [];
}

export async function searchSessions(query: string): Promise<Record<string, string>> {
  const response = await get("/search", { q: query });
  if (!response) return {};
  const data = await response.json().catch(() => null);
  if (!Array.isArray(data)) return {};
  const hits: Record<string, string> = {};
  for (const item of data) {
    if (item && typeof item.id === "string" && typeof item.snippet === "string") {
      hits[item.id] = item.snippet;
    }
  }
  return hits;
}

let polling = false;

let streamed = () => false;

/** Sets the check for an event stream that delivers the status changes. The page polls when it returns false. */
export function setStatusStreamed(on: () => boolean) {
  streamed = on;
}

async function pollStatus() {
  if (document.hidden || polling || streamed()) return;
  polling = true;
  try {
    const response = await get("/status");
    if (!response) return;
    applyStatus(await response.json());
  } finally {
    polling = false;
  }
}

/** Shows the state of each live session. */
export function applyStatus(next: Record<string, LiveStatus>) {
  if (push.on) setBadge(Object.values(next).filter((status) => status.state === "blocked").length);
  const prev = sidebar.live;
  if (JSON.stringify(next) === JSON.stringify(prev)) return;
  reconcileStatusUnread(
    prev,
    next,
    sidebar.unread,
    (id) => seen.has(id) || (!document.hidden && (actions?.isVisible?.(id) ?? id === sidebar.current)),
  );
  for (const id of seen) {
    if (prev[id]?.state !== "working" || next[id]?.state !== "working") seen.delete(id);
  }

  sidebar.live = next;
  if (sidebar.open && sidebar.list.some((entry) => !entry.live !== !(entry.id in next))) listSessions();
}

setInterval(listSessions, 30000);
setInterval(pollStatus, 2000);

/** Parses the UTC creation timestamp (ms since epoch) from a `YYYYMMDDTHHMMSS-...` session ID. */
export function sessionCreatedMs(id: string): number | null {
  const m = /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})-/.exec(id);
  if (!m) return null;
  const ms = Date.UTC(Number(m[1]), Number(m[2]) - 1, Number(m[3]), Number(m[4]), Number(m[5]), Number(m[6]));
  return Number.isFinite(ms) ? ms : null;
}

/** A short age, such as "now", "5m", "3h" or a date. */
export function sessionWhen(ms: number) {
  const date = new Date(ms);
  const now = new Date();
  const minutes = Math.floor((now.getTime() - date.getTime()) / 60000);
  if (minutes < 1) return "now";
  if (minutes < 60) return `${minutes}m`;
  if (date.toDateString() === now.toDateString()) return `${Math.floor(minutes / 60)}h`;
  const options: Intl.DateTimeFormatOptions = { month: "short", day: "numeric" };
  if (date.getFullYear() !== now.getFullYear()) options.year = "numeric";
  return date.toLocaleDateString(undefined, options);
}

export function sessionProject(entry: SessionEntry, groupBy = "project"): string {
  if (groupBy && entry.vars && typeof entry.vars === "object" && !Array.isArray(entry.vars)) {
    const value = (entry.vars as Record<string, unknown>)[groupBy];
    if (typeof value === "string" && value.length > 0) return value;
    if (typeof value === "number" || typeof value === "boolean") return String(value);
  }
  return entry.cwd || "";
}

/** Maps each distinct project path to the shortest unique trailing path label. */
export function projectLabels(projects: Iterable<string>): Map<string, string> {
  const unique = [...new Set(projects)];
  const parts = new Map<string, string[]>();
  const depth = new Map<string, number>();
  for (const path of unique) {
    const segs = path.split("/").filter(Boolean);
    parts.set(path, segs);
    depth.set(path, 1);
  }
  const labelOf = (path: string) => {
    const segs = parts.get(path) ?? [];
    if (segs.length === 0) return path || "Other";
    const take = Math.min(depth.get(path) ?? 1, segs.length);
    return segs.slice(segs.length - take).join("/");
  };

  for (let pass = 0; pass < 16; pass++) {
    const buckets = new Map<string, string[]>();
    for (const path of unique) {
      const key = labelOf(path);
      buckets.set(key, [...(buckets.get(key) ?? []), path]);
    }
    let changed = false;
    for (const group of buckets.values()) {
      if (group.length <= 1) continue;
      for (const path of group) {
        const cur = depth.get(path) ?? 1;
        const max = (parts.get(path) ?? []).length;
        if (cur < max) {
          depth.set(path, cur + 1);
          changed = true;
        }
      }
    }
    if (!changed) break;
  }

  const labels = new Map<string, string>();
  for (const path of unique) labels.set(path, labelOf(path));
  return labels;
}

/** Short label for a session's workspace or subdirectory when it differs from its project root. */
export function workspaceLabel(cwd: string, project: string): string {
  if (!cwd || !project || cwd === project) return "";
  const prefix = project.endsWith("/") ? project : `${project}/`;
  if (cwd.startsWith(prefix)) return cwd.slice(prefix.length);
  const slash = cwd.lastIndexOf("/");
  return slash >= 0 && slash < cwd.length - 1 ? cwd.slice(slash + 1) : cwd;
}

export function entryLive(
  entry: SessionEntry,
  liveMap = sidebar.live,
  overrides = sidebar.liveOverrides,
): LiveStatus | null {
  return overrides[entry.id] ?? liveMap[entry.id] ?? (entry.live ? { state: entry.live, activity: entry.activity, jobs: entry.jobs } : null);
}

function hasSessionUnread(sessionId: string, unread: ReadonlySet<string>): boolean {
  if (unread.has(sessionId)) return true;
  const prefix = `${sessionId}/`;
  for (const key of unread) {
    if (key.startsWith(prefix)) return true;
  }
  return false;
}

export function entryProgramStatus(
  entry: SessionEntry,
  liveMap = sidebar.live,
  overrides = sidebar.liveOverrides,
  unread: ReadonlySet<string> = sidebar.unread,
): ProgramStatus {
  return programStatusOf(entryLive(entry, liveMap, overrides), hasSessionUnread(entry.id, unread));
}

export function groupProgramState(
  entries: SessionEntry[],
  liveMap = sidebar.live,
  overrides = sidebar.liveOverrides,
  unread: ReadonlySet<string> = sidebar.unread,
): Exclude<ProgramState, "idle"> | null {
  const best = highestProgramState(
    entries.map((entry) => entryProgramStatus(entry, liveMap, overrides, unread).state),
  );
  return best === "idle" ? null : best;
}

export function hasBlockedSession(
  liveMap = sidebar.live,
  overrides = sidebar.liveOverrides,
): boolean {
  for (const status of Object.values(overrides)) {
    if (status.state === "blocked") return true;
  }
  for (const [id, status] of Object.entries(liveMap)) {
    if (!(id in overrides) && status.state === "blocked") return true;
  }
  return false;
}
