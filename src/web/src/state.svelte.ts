import { MediaQuery } from "svelte/reactivity";
import type { Available, Level, SessionChoice } from "$protocol";
import type { Colors } from "./conversions.svelte.ts";
import { changed, fits, parseDevice, resolve, type Options, type Path, type Values } from "./options.ts";
import { narrow } from "./sidebar/store.svelte.ts";

export const token = new URLSearchParams(location.search).get("token") ?? "";

/** The events that a notification can be about. */
export const notifyEvents = ["waiting", "failed", "finished", "alert"] as const;
export type NotifyEvent = (typeof notifyEvents)[number];

export interface Look {
  sidebar: boolean;
  sidebarWidth: number;
  searchWidth: number;
  notifications: boolean;
  notify: Record<NotifyEvent, boolean>;
}

export const SEARCH_WIDTH = 380;

function loadLook(): Look {
  const look: Look = {
    sidebar: true,
    sidebarWidth: 250,
    searchWidth: SEARCH_WIDTH,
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
      if (typeof saved[name] === typeof look[name]) (look as unknown as Record<string, unknown>)[name] = saved[name];
    }
  } catch {}
  return look;
}

/** Whether the screen is too small for splits. It shows only the focused pane of a tab. */
export const small = new MediaQuery("(max-width: 760px)");

const systemDark = new MediaQuery("(prefers-color-scheme: dark)");

const deviceKey = "jig.web.options";

function savedDevice(): string | null {
  try {
    return localStorage.getItem(deviceKey);
  } catch {
    return null;
  }
}

/** The options in effect. Each one updates on its own, so a change to one does not affect readers of the others. */
class OptionsView implements Options {
  readonly #read: () => Options;
  #all = $derived.by(() => this.#read());
  theme = $derived(this.#all.theme);
  scheme = $derived(this.#all.scheme);
  font = $derived(this.#all.font);
  width = $derived(this.#all.width);
  footer = $derived(this.#all.footer);
  thinking = $derived(this.#all.thinking);
  tool_presentation = $derived(this.#all.tool_presentation);
  tools = $derived(this.#all.tools);
  tool_group_min = $derived(this.#all.tool_group_min);
  divider = $derived(this.#all.divider);
  timestamps = $derived(this.#all.timestamps);
  group_by = $derived(this.#all.group_by);
  keys = $derived(this.#all.keys);
  icons = $derived(this.#all.icons);

  constructor(read: () => Options) {
    this.#read = read;
  }
}

/** The page's own state, the same for every pane. */
class App {
  /** The options that `init.lua` sets. */
  given = $state.raw<Values>({});
  /** The options changed on this device. */
  device = $state.raw<Values>(parseDevice(savedDevice()));
  readonly options: Options = new OptionsView(() => resolve(this.given, this.device, small.current));
  /** Whether the page has dark colors. */
  readonly dark = $derived(this.options.scheme === "dark" || (this.options.scheme === "system" && systemDark.current));
  /** The page's colors, once its theme is applied. */
  colors = $state.raw<Colors | null>(null);
  look = $state(loadLook());
  settingsOpen = $state(false);
  paletteOpen = $state(false);
  /** The action whose parameters the command palette asks for when it opens. */
  paletteAction: { action: Available; args: Record<string, unknown> } | null = null;
  dirPickerOpen = $state(false);
  sessionInfoOpen = $state(false);
  renaming = $state(false);

  constructor() {
    globalThis.addEventListener?.("storage", ({ key, newValue }) => {
      if (key === deviceKey || key === null) this.device = parseDevice(newValue);
    });
  }

  /** Changes one option on this device. Returns false if `value` does not fit. */
  set(path: Path, value: unknown): boolean {
    if (!fits(path, value)) return false;
    this.#save(changed(this.given, this.device, path, value, small.current));
    return true;
  }

  /** Removes the device's value of `path`, or all of its values. */
  reset(path?: Path) {
    const { [path as Path]: _, ...rest } = this.device;
    this.#save(path ? rest : {});
  }

  #save(device: Values) {
    this.device = device;
    try {
      localStorage.setItem(deviceKey, JSON.stringify(device));
    } catch {}
  }
}

export const app = new App();

/** The thinking levels of the model `model`. */
export function levels(models: SessionChoice[], model: string): Level[] {
  return models.find((choice) => choice.name === model)?.levels ?? [];
}

export function startsOpen() {
  return app.look.sidebar && !narrow.matches;
}

export { shortPath } from "./path.ts";
