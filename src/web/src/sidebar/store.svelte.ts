import type { Agent, LiveStatus, SessionEntry } from "../protocol.ts";

const token = new URLSearchParams(location.search).get("token") ?? "";

export const narrow = matchMedia("(max-width: 760px)");

export const sidebar = $state({
  open: false,
  /** Lists the sessions of every directory, not only the current one. */
  all: false,
  list: [] as SessionEntry[],
  live: {} as Record<string, LiveStatus>,
  cwd: "",
  current: "",
  viewing: null as string | null,
  agents: [] as Agent[],
  agentsOpen: true,
});

export interface SidebarActions {
  open(id: string): void;
  view(id: string | null): void;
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

export async function listSessions() {
  if (!sidebar.open) return;
  const params = new URLSearchParams({ token, all: sidebar.all ? "1" : "0", cwd: sidebar.cwd });
  const response = await fetch(`/sessions?${params}`).catch(() => null);
  if (!response?.ok) return;
  sidebar.list = await response.json();
}

let polling = false;

async function pollStatus() {
  if (!sidebar.open || document.hidden || polling) return;
  polling = true;
  try {
    const response = await fetch(`/status?token=${encodeURIComponent(token)}`).catch(() => null);
    if (!response?.ok) return;
    const next: Record<string, LiveStatus> = await response.json();
    if (JSON.stringify(next) === JSON.stringify(sidebar.live)) return;
    sidebar.live = next;
    if (sidebar.list.some((entry) => !entry.live !== !(entry.id in next))) listSessions();
  } finally {
    polling = false;
  }
}

setInterval(listSessions, 30000);
setInterval(pollStatus, 2000);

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

export function sessionGroup(ms: number) {
  const day = new Date(ms).toDateString();
  const today = new Date();
  if (day === today.toDateString()) return "Today";
  today.setDate(today.getDate() - 1);
  if (day === today.toDateString()) return "Yesterday";
  return "Earlier";
}

/** The session ID of an agent's ID, for the main agent of a session. */
export function rootId(id: string) {
  return id.endsWith("/0") ? id.slice(0, -2) : id;
}
