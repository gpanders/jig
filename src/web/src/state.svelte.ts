import { MediaQuery } from "svelte/reactivity";
import type { Level, SessionChoice } from "$protocol";
import { isValidIconsOption, normalizeIconsOption, type IconsOption } from "./icons.ts";
import { narrow } from "./sidebar/store.svelte.ts";
import { defaultToolGroupMin } from "./transcript/group.ts";

export const token = new URLSearchParams(location.search).get("token") ?? "";

export const defaults = {
  thinking: "hidden",
  tools: "coalesced",
  tool_group_min: defaultToolGroupMin,
  tool_presentation: "compact",
  divider: 900,
  timestamps: false,
  cost: true,
  group_by: "project",
  icons: {} as IconsOption,
};

export const choices = {
  thinking: ["hidden", "collapsed", "expanded"],
  tool_presentation: ["compact", "name", "both", "neither"],
  tools: ["coalesced", "collapsed", "expanded"],
} as const;

export interface Options {
  thinking: (typeof choices.thinking)[number];
  tool_presentation: (typeof choices.tool_presentation)[number];
  tools: (typeof choices.tools)[number];
  /** Minimum consecutive completed calls collapsed into a group (at least 2). */
  tool_group_min: number;
  /** Seconds between two prompts that put a divider between them. */
  divider: number;
  timestamps: boolean;
  /** Whether to show the session cost estimate in the footer. */
  cost: boolean;
  /** Session variable name used to group sidebar sessions, or empty to group by cwd. */
  group_by: string;
  /** Named vector icon overrides (`false` disables all icons). */
  icons: IconsOption;
}

export const lookChoices = {
  theme: ["neutral", "warm"],
  font: ["sans", "serif"],
  scheme: ["system", "light", "dark"],
} as const;

export const labels: Record<string, string> = {
  neutral: "Neutral", warm: "Warm", sans: "Sans", serif: "Serif",
  system: "System", light: "Light", dark: "Dark",
  compact: "Compact", name: "Name", both: "Both", neither: "Neither",
  hidden: "Hidden", collapsed: "Collapsed", expanded: "Expanded", coalesced: "Grouped",
  false: "Hidden", true: "Shown",
};

/** The events that a notification can be about. */
export const notifyEvents = ["waiting", "failed", "finished", "alert"] as const;
export type NotifyEvent = (typeof notifyEvents)[number];

export interface Look {
  theme: (typeof lookChoices.theme)[number];
  font: (typeof lookChoices.font)[number];
  scheme: (typeof lookChoices.scheme)[number];
  sidebar: boolean;
  sidebarWidth: number;
  notifications: boolean;
  notify: Record<NotifyEvent, boolean>;
}

function loadLook(): Look {
  const look: Look = {
    theme: "neutral",
    font: "sans",
    scheme: "system",
    sidebar: true,
    sidebarWidth: 250,
    notifications: true,
    notify: { waiting: true, failed: true, finished: false, alert: true },
  };
  try {
    const saved = JSON.parse(localStorage.getItem("jig.web.look") ?? "{}");
    for (const event of notifyEvents) {
      const on = saved.notify?.[event];
      if (typeof on === "boolean") look.notify[event] = on;
    }
    for (const name of Object.keys(look) as (keyof Look)[]) {
      if (name === "notify") continue;
      const fits = name in lookChoices
        ? (lookChoices[name as keyof typeof lookChoices] as readonly unknown[]).includes(saved[name])
        : typeof saved[name] === typeof look[name];
      if (fits) (look as unknown as Record<string, unknown>)[name] = saved[name];
    }
  } catch {}
  return look;
}

/** Whether the screen is too small for splits. It shows only the focused pane of a tab. */
export const small = new MediaQuery("(max-width: 760px)");

/** The page's own state, the same for every pane. */
export const app = $state({
  options: { ...defaults } as Options,
  optionsLoaded: false,
  look: loadLook(),
  settingsOpen: false,
  paletteOpen: false,
  dirPickerOpen: false,
  sessionInfoOpen: false,
  renaming: false,
});

/** Reads the options that `jig.web` sets, and lists the ones that do not fit. */
export function readOptions(given: unknown): { options: Options; invalid: string[] } {
  const options: Options = { ...defaults, icons: {} } as Options;
  const invalid: string[] = [];
  const known = defaults as Record<string, unknown>;
  for (const [name, value] of Object.entries((given ?? {}) as Record<string, unknown>)) {
    if (name === "icons") {
      if (isValidIconsOption(value)) options.icons = normalizeIconsOption(value);
      else invalid.push(`invalid web option ${name}: ${JSON.stringify(value)}`);
      continue;
    }
    if (name === "tool_group_min") {
      if (typeof value === "number" && Number.isSafeInteger(value) && value >= 2) options.tool_group_min = value;
      else invalid.push(`invalid web option ${name}: ${JSON.stringify(value)}`);
      continue;
    }
    const fits = name in choices
      ? (choices[name as keyof typeof choices] as readonly unknown[]).includes(value)
      : typeof value === typeof known[name] && !(typeof value === "number" && value < 0);
    if (fits) (options as unknown as Record<string, unknown>)[name] = value;
    else invalid.push(`invalid web option ${name}: ${JSON.stringify(value)}`);
  }
  return { options, invalid };
}

/** The thinking levels of the model `model`. */
export function levels(models: SessionChoice[], model: string): Level[] {
  return models.find((choice) => choice.name === model)?.levels ?? [];
}

export function startsOpen() {
  return app.look.sidebar && !narrow.matches;
}

export { shortPath } from "./path.ts";
