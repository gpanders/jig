import { SvelteMap } from "svelte/reactivity";
import type { Agent, Available, Job, Level, Session, SessionChoice, Status, UsageReport } from "./protocol.ts";
import { narrow, rootId } from "./sidebar/store.svelte.ts";

export const token = new URLSearchParams(location.search).get("token") ?? "";

export const defaults = { thinking: "hidden", tools: "coalesced", divider: 900, timestamps: false };

export const choices = {
  thinking: ["hidden", "collapsed", "expanded"],
  tools: ["coalesced", "collapsed", "expanded"],
} as const;

export interface Options {
  thinking: (typeof choices.thinking)[number];
  tools: (typeof choices.tools)[number];
  /** Seconds between two prompts that put a divider between them. */
  divider: number;
  timestamps: boolean;
}

export const lookChoices = {
  theme: ["neutral", "warm"],
  font: ["sans", "serif"],
  scheme: ["system", "light", "dark"],
} as const;

export const labels: Record<string, string> = {
  neutral: "Neutral", warm: "Warm", sans: "Sans", serif: "Serif",
  system: "System", light: "Light", dark: "Dark",
  hidden: "Hidden", collapsed: "Collapsed", expanded: "Expanded", coalesced: "Grouped",
  false: "Hidden", true: "Shown",
};

export interface Look {
  theme: (typeof lookChoices.theme)[number];
  font: (typeof lookChoices.font)[number];
  scheme: (typeof lookChoices.scheme)[number];
  sidebar: boolean;
  sidebarWidth: number;
}

function loadLook(): Look {
  const look: Look = { theme: "neutral", font: "sans", scheme: "system", sidebar: true, sidebarWidth: 250 };
  try {
    const saved = JSON.parse(localStorage.getItem("jig.web.look") ?? "{}");
    for (const name of Object.keys(look) as (keyof Look)[]) {
      const fits = name in lookChoices
        ? (lookChoices[name as keyof typeof lookChoices] as readonly unknown[]).includes(saved[name])
        : typeof saved[name] === typeof look[name];
      if (fits) (look as unknown as Record<string, unknown>)[name] = saved[name];
    }
  } catch {}
  return look;
}

export interface Attachment {
  id: number;
  name: string;
  previewUrl: string;
  path: string;
  error: string;
  uploading: boolean;
  done: Promise<void>;
}

export const app = $state({
  session: null as Session | null,
  /** The session that the page attaches to before the core confirms it. */
  connecting: "",
  sessionTitle: "",
  agents: new SvelteMap<string, Agent>(),
  /** The child agent in view, or null for the main agent. */
  viewing: null as string | null,
  /** The title of the agent in view, kept after the agent ends. */
  viewingTitle: "",
  models: [] as SessionChoice[],
  selection: { model: "", level: null as Level | null },
  usage: null as UsageReport | null,
  status: null as Status | null,
  running: false,
  /** Replaces the status line, for states of the connection. */
  line: { text: "connecting", kind: "" } as { text: string; kind: string } | null,
  available: new SvelteMap<string, Available>(),
  jobs: new SvelteMap<string, Job>(),
  queued: [] as string[],
  prompt: "",
  attachments: [] as Attachment[],
  restartPending: "",
  options: { ...defaults } as Options,
  look: loadLook(),
  settingsOpen: false,
  paletteOpen: false,
  dirPickerOpen: false,
  renaming: false,
});

/** Reads the options that `jig.web` sets, and lists the ones that do not fit. */
export function readOptions(given: unknown): { options: Options; invalid: string[] } {
  const options: Options = { ...defaults } as Options;
  const invalid: string[] = [];
  const known = defaults as Record<string, unknown>;
  for (const [name, value] of Object.entries((given ?? {}) as Record<string, unknown>)) {
    const fits = name in choices
      ? (choices[name as keyof typeof choices] as readonly unknown[]).includes(value)
      : typeof value === typeof known[name] && !(typeof value === "number" && value < 0);
    if (fits) (options as unknown as Record<string, unknown>)[name] = value;
    else invalid.push(`invalid web option ${name}: ${JSON.stringify(value)}`);
  }
  return { options, invalid };
}

/** The ID of the agent in view. */
export function viewed() {
  return app.viewing ?? app.session?.id ?? app.connecting;
}

export function viewedAgent() {
  return app.viewing ? app.agents.get(app.viewing) : undefined;
}

export function viewedTitle() {
  if (!app.viewing) return app.sessionTitle;
  const agent = viewedAgent();
  return agent ? agent.title || agent.name : app.viewingTitle;
}

export function levels(): Level[] {
  return app.models.find((choice) => choice.name === app.selection.model)?.levels ?? [];
}

export function isViewed(agent: string) {
  return rootId(agent) === rootId(viewed());
}

export function startsOpen() {
  return app.look.sidebar && !narrow.matches;
}
