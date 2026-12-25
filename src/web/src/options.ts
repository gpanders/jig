import { isValidIconsOption, normalizeIconsOption, type IconsOption } from "./icons.ts";
import { defaultKeys, isBinding, type KeyBinding } from "./keys.ts";
import { defaultToolGroupMin } from "./transcript/group.ts";

/** A footer part: the name of a value, a `spacer`, a context meter with a style, or fixed text. */
export type FooterPart = string | { part: "context"; as: ContextStyle } | { text: string };
export type ContextStyle = (typeof contextStyles)[number];

export const contextStyles = ["bar", "ring", "percent", "tokens"] as const;

/** The style of a context part that names none. */
export const defaultContextStyle = (phone: boolean): ContextStyle => (phone ? "ring" : "bar");

/** The footer parts by name, besides `var.NAME` and fixed text. */
export const footerParts = {
  spacer: "Spacer",
  cwd: "Directory",
  title: "Session title",
  model: "Model",
  thinking: "Thinking level",
  context: "Context",
  "usage.cost": "Cost",
  "usage.input": "Input tokens",
  "usage.output": "Output tokens",
  "usage.cache_hit": "Cache hit",
} as const;

export const choices = {
  theme: ["neutral", "warm"],
  scheme: ["system", "light", "dark"],
  width: ["narrow", "medium", "full"],
  thinking: ["hidden", "collapsed", "expanded"],
  tool_presentation: ["icon", "name", "both", "neither"],
  tools: ["coalesced", "collapsed", "expanded"],
} as const;

type Choice<K extends keyof typeof choices> = (typeof choices)[K][number];

export interface Options {
  theme: Choice<"theme">;
  scheme: Choice<"scheme">;
  /** Font family names, or `system`. `size` is the reply text's size in pixels. */
  font: { reply: string; interface: string; code: string; size: number };
  /** The widest that the transcript and the prompt box get. */
  width: Choice<"width">;
  /** The parts next to the message box. Spacers share the free space. */
  footer: FooterPart[];
  thinking: Choice<"thinking">;
  tool_presentation: Choice<"tool_presentation">;
  tools: Choice<"tools">;
  /** Minimum consecutive completed calls collapsed into a group (at least 2). */
  tool_group_min: number;
  /** Seconds between two prompts that put a divider between them. */
  divider: number;
  timestamps: boolean;
  /** Session variable name used to group sidebar sessions, or empty to group by cwd. */
  group_by: string;
  /** Key bindings, oldest first. */
  keys: KeyBinding[];
  /** Named vector icon overrides (`false` disables all icons). */
  icons: IconsOption;
}

export const fontSizes = { min: 12, max: 28 };

export const defaults: Options = {
  theme: "neutral",
  scheme: "system",
  font: { reply: "system", interface: "system", code: "system", size: 16 },
  width: "medium",
  footer: ["cwd", "spacer", "model", "thinking", "usage.cost", "context"],
  thinking: "hidden",
  tools: "coalesced",
  tool_group_min: defaultToolGroupMin,
  tool_presentation: "icon",
  divider: 900,
  timestamps: false,
  group_by: "project",
  keys: defaultKeys,
  icons: {},
};

const phoneFooter = defaults.footer.slice(2);

/** The path of one value, such as `tools` or `font.reply`. */
export type Path = Exclude<keyof Options, "font"> | `font.${keyof Options["font"]}`;
/** Some options, by path. */
export type Values = Partial<Record<Path, unknown>>;

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const isFont = (value: unknown) => typeof value === "string" && /^[\p{L}\p{N}][\p{L}\p{N} ._-]{0,63}$/u.test(value);
const isPart = (part: unknown) =>
  typeof part === "string"
    ? part in footerParts || /^var\.\S+$/.test(part)
    : isRecord(part) && (typeof part.text === "string" ||
      (part.part === "context" && (contextStyles as readonly unknown[]).includes(part.as)));
const isEmpty = (value: unknown) => isRecord(value) && Object.keys(value).length === 0;
const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b);
const isCount = (value: unknown, min: number) => typeof value === "number" && Number.isSafeInteger(value) && value >= min;

const checks: Record<Path, (value: unknown) => boolean> = {
  ...(Object.fromEntries(
    Object.entries(choices).map(([name, values]) => [name, (value: unknown) => (values as readonly unknown[]).includes(value)]),
  ) as Record<keyof typeof choices, (value: unknown) => boolean>),
  "font.reply": isFont,
  "font.interface": isFont,
  "font.code": isFont,
  "font.size": (value) => isCount(value, fontSizes.min) && (value as number) <= fontSizes.max,
  footer: (value) => isEmpty(value) || (Array.isArray(value) && value.every(isPart)),
  tool_group_min: (value) => isCount(value, 2),
  divider: (value) => typeof value === "number" && value >= 0,
  timestamps: (value) => typeof value === "boolean",
  group_by: (value) => typeof value === "string",
  keys: (value) => isEmpty(value) || (Array.isArray(value) && value.every(isBinding)),
  icons: isValidIconsOption,
};

/** Whether `value` is valid for `path`. */
export const fits = (path: string, value: unknown): path is Path => Object.hasOwn(checks, path) && checks[path as Path](value);

/** Reads the options that `init.lua` changes from their defaults, and lists the ones that do not fit. */
export function readOptions(from: unknown): { given: Values; invalid: string[] } {
  const given: Values = {};
  const invalid: string[] = [];
  const read = (path: string, value: unknown) => {
    if (!fits(path, value)) {
      invalid.push(`invalid web option ${path}: ${JSON.stringify(value)}`);
      return;
    }
    const read = normal(path, value);
    if (!same(read, valueAt(defaults, path))) given[path] = read;
  };
  for (const [name, value] of Object.entries(isRecord(from) ? from : {})) {
    if (name === "font" && isRecord(value)) {
      for (const [key, item] of Object.entries(value)) read(`font.${key}`, item);
    } else if (name === "keys" && Array.isArray(value)) {
      for (const item of value) if (!isBinding(item)) invalid.push(`invalid web key binding: ${JSON.stringify(item)}`);
      read(name, value.filter(isBinding));
    } else {
      read(name, value);
    }
  }
  return { given, invalid };
}

function normal(path: Path, value: unknown): unknown {
  if (path === "icons") return normalizeIconsOption(value as IconsOption);
  if (path === "keys") {
    const bindings = Array.isArray(value) ? (value as KeyBinding[]) : [];
    return bindings.map(({ key, action, args }) => ({ key, ...(action && { action }), ...(args && { args }) }));
  }
  return path === "footer" && !Array.isArray(value) ? [] : value;
}

/** Reads the values saved on the device. Drops the ones that do not fit. */
export function parseDevice(json: string | null): Values {
  try {
    const saved: unknown = JSON.parse(json ?? "{}");
    return Object.fromEntries(Object.entries(isRecord(saved) ? saved : {}).filter(([path, value]) => fits(path, value)));
  } catch {
    return {};
  }
}

/**
 * The options in effect. A device's value wins over the given one, which wins
 * over the default. On a `phone` the default footer leaves out the directory.
 */
export function resolve(given: Values, device: Values, phone = false): Options {
  const footer = phone ? phoneFooter : defaults.footer;
  const options = { ...defaults, footer, font: { ...defaults.font } } as unknown as Record<string, unknown>;
  for (const [path, value] of Object.entries({ ...given, ...device })) {
    if (path.startsWith("font.")) (options.font as Record<string, unknown>)[path.slice(5)] = value;
    else options[path] = value;
  }
  return options as unknown as Options;
}

export function valueAt(options: Options, path: Path): unknown {
  return path.startsWith("font.")
    ? options.font[path.slice(5) as keyof Options["font"]]
    : options[path as keyof Options];
}

/** The device's values after `path` changes to `value`. A value equal to the inherited one is not kept. */
export function changed(given: Values, device: Values, path: Path, value: unknown, phone = false): Values {
  const { [path]: _, ...rest } = device;
  const inherited = valueAt(resolve(given, {}, phone), path);
  return same(inherited, value) ? rest : { ...rest, [path]: value };
}

function lua(value: unknown): string {
  if (typeof value === "string") {
    return `"${value.replace(/[\\"]/g, "\\$&").replace(/\n/g, "\\n").replace(/\r/g, "\\r").replace(/\0/g, "\\0")}"`;
  }
  if (Array.isArray(value)) return value.length > 0 ? `{ ${value.map(lua).join(", ")} }` : "{}";
  if (isRecord(value)) return `{ ${Object.entries(value).map(([key, item]) => `${/^[a-z_]\w*$/i.test(key) ? key : `[${lua(key)}]`} = ${lua(item)}`).join(", ")} }`;
  return String(value);
}

/** An `init.lua` hook that sets `values`. */
export function luaFor(values: Values): string {
  const lines: string[] = [];
  const font: Record<string, unknown> = {};
  for (const [path, value] of Object.entries(values)) {
    if (path.startsWith("font.")) font[path.slice(5)] = value;
    else lines.push(`event.options.${path} = ${lua(value)}`);
  }
  if (Object.keys(font).length > 0) lines.push(`event.options.font = ${lua(font)}`);
  return `jig.on("ui_attach", function(_, event)
  if event.name ~= "web" then return end
${lines.map((line) => `  ${line}\n`).join("")}end)
`;
}
