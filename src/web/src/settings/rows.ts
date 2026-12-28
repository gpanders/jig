import type { choices } from "../options.ts";
import type { NotifyEvent } from "../state.svelte.ts";

export const pages = ["Look", "Text", "Transcript", "Footer", "Notifications"] as const;
export type Page = (typeof pages)[number];

export type Row = { page: Page; label: string; hint?: string; words?: string } & (
  | { kind: "choice"; id: keyof typeof choices; names: Record<string, string> }
  | { kind: "switch"; id: "timestamps" }
  | { kind: "font"; id: "font.reply" | "font.interface" | "font.code" }
  | { kind: "size"; id: "font.size" }
  | { kind: "footer"; id: "footer" }
  | { kind: "notifications"; id: "notifications" }
  | { kind: "event"; id: `notify.${NotifyEvent}`; event: NotifyEvent }
  | { kind: "details"; id: "details" }
);

const amounts = { hidden: "Hidden", collapsed: "Collapsed", expanded: "Expanded" };

export const rows: Row[] = [
  { page: "Look", kind: "choice", id: "theme", label: "Theme", names: { neutral: "Neutral", warm: "Warm" } },
  { page: "Look", kind: "choice", id: "scheme", label: "Mode", names: { system: "System", light: "Light", dark: "Dark" } },
  { page: "Look", kind: "choice", id: "width", label: "Column width", names: { narrow: "Narrow", medium: "Medium", full: "Full" } },
  { page: "Text", kind: "font", id: "font.reply", label: "Reply font" },
  { page: "Text", kind: "size", id: "font.size", label: "Reply size" },
  { page: "Text", kind: "font", id: "font.interface", label: "Interface font" },
  { page: "Text", kind: "font", id: "font.code", label: "Code font", words: "monospace" },
  { page: "Transcript", kind: "choice", id: "tools", label: "Tool calls", names: { coalesced: "Grouped", collapsed: "Collapsed", expanded: "Expanded" } },
  { page: "Transcript", kind: "choice", id: "tool_presentation", label: "Tool labels", names: { icon: "Icon", name: "Name", both: "Both", neither: "Neither" } },
  { page: "Transcript", kind: "choice", id: "thinking", label: "Thinking", names: amounts },
  { page: "Transcript", kind: "switch", id: "timestamps", label: "Timestamps" },
  { page: "Footer", kind: "footer", id: "footer", label: "Footer", words: "cost context model directory spacer drag" },
  { page: "Notifications", kind: "notifications", id: "notifications", label: "Notifications on this device" },
  { page: "Notifications", kind: "event", id: "notify.waiting", event: "waiting", label: "Questions", hint: "A session needs your answer" },
  { page: "Notifications", kind: "event", id: "notify.failed", event: "failed", label: "Failed turns", hint: "A turn ends with an error" },
  { page: "Notifications", kind: "event", id: "notify.finished", event: "finished", label: "Finished turns", hint: "A turn completes" },
  { page: "Notifications", kind: "event", id: "notify.alert", event: "alert", label: "Alerts from scripts", hint: "A script calls jig.notify with an alert" },
  { page: "Notifications", kind: "details", id: "details", label: "Show session details", hint: "The title and the message" },
];

/** The rows that contain every word of `query`. */
export function findRows(query: string): Row[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  return rows.filter((row) => {
    const names = row.kind === "choice" ? Object.values(row.names).join(" ") : "";
    const text = `${row.page} ${row.label} ${row.hint ?? ""} ${row.words ?? ""} ${names}`.toLowerCase();
    return words.every((word) => text.includes(word));
  });
}

/** Font names to choose from. */
export const fonts = {
  "font.reply": ["system", "Charter", "New York", "Georgia", "Avenir Next", "Helvetica Neue"],
  "font.interface": ["system", "Avenir Next", "Helvetica Neue", "Verdana"],
  "font.code": ["system", "SF Mono", "Menlo", "JetBrains Mono", "Fira Code", "Courier New"],
};
