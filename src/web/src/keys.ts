/** Runs an action when `key` is pressed. Without an `action`, it turns off the older bindings of the key. */
export interface KeyBinding {
  key: string;
  action?: string;
  args?: Record<string, unknown>;
}

export const webActions = ["web.command_palette", "web.record", "web.prev_prompt", "web.next_prompt", "web.search"] as const;

export const defaultKeys: KeyBinding[] = [
  { key: "ctrl+k", action: "web.command_palette" },
  { key: "super+k", action: "web.command_palette" },
  { key: "ctrl+shift+p", action: "web.command_palette" },
  { key: "super+shift+p", action: "web.command_palette" },
  { key: "ctrl+shift+f", action: "web.search" },
  { key: "super+shift+f", action: "web.search" },
  { key: "ctrl+m", action: "web.record" },
  { key: "alt+up", action: "web.prev_prompt" },
  { key: "alt+down", action: "web.next_prompt" },
];

type KeyPress = Pick<KeyboardEvent, "key" | "code" | "ctrlKey" | "altKey" | "shiftKey" | "metaKey">;

const modifiers = { ctrl: "ctrlKey", alt: "altKey", shift: "shiftKey", super: "metaKey" } as const;
type Modifier = keyof typeof modifiers;
const modifierNames = Object.keys(modifiers) as Modifier[];

const modifierAliases: Record<string, Modifier> = {
  ctrl: "ctrl", control: "ctrl",
  alt: "alt", opt: "alt", option: "alt",
  shift: "shift",
  super: "super", cmd: "super", command: "super", meta: "super", win: "super",
};

const named: Record<string, string> = {
  esc: "Escape", escape: "Escape", enter: "Enter", return: "Enter", tab: "Tab", space: " ",
  backspace: "Backspace", delete: "Delete", insert: "Insert",
  left: "ArrowLeft", right: "ArrowRight", up: "ArrowUp", down: "ArrowDown",
  home: "Home", end: "End", pageup: "PageUp", pagedown: "PageDown",
  ...Object.fromEntries(Array.from({ length: 12 }, (_, i) => [`f${i + 1}`, `F${i + 1}`])),
};

interface Key {
  held: Set<Modifier>;
  /** The key's `KeyboardEvent.key`, in lowercase when it is a letter. */
  base: string;
}

const isPrintable = (base: string) => [...base].length === 1;
const isLetter = (base: string) => isPrintable(base) && base.toLowerCase() !== base.toUpperCase();

function parse(spec: string): Key | null {
  const held = new Set<Modifier>();
  let base: string | null = null;
  for (const part of spec.split("+")) {
    const name = part.toLowerCase();
    if (Object.hasOwn(modifierAliases, name)) {
      held.add(modifierAliases[name]!);
      continue;
    }
    if (base !== null) return null;
    if (Object.hasOwn(named, name)) base = named[name]!;
    else if (isPrintable(part) && part !== ">" && part.trim()) base = part;
    else return null;
  }
  if (base === null) return null;
  if (isLetter(base)) {
    if (held.size === 0 && base !== base.toLowerCase()) held.add("shift");
    base = base.toLowerCase();
  }
  return { held, base };
}

/** The pressed key. Uses the key's position when a modifier or the layout replaces its ASCII letter or digit. */
function pressed({ key, code }: KeyPress): string {
  const position = /^(?:Key|Digit)(.)$/.exec(code)?.[1];
  if (position && (key === "Dead" || (isPrintable(key) && !/^[ -~]$/.test(key)))) return position.toLowerCase();
  return isLetter(key) ? key.toLowerCase() : key;
}

function matches({ held, base }: Key, event: KeyPress): boolean {
  if (pressed(event) !== base) return false;
  const typedWithShift = isPrintable(base) && !isLetter(base) && base !== " ";
  return modifierNames.every((name) =>
    held.has(name) === event[modifiers[name]] || (name === "shift" && typedWithShift && !held.has(name)));
}

/** Whether `value` is a binding that the page can run. */
export function isBinding(value: unknown): value is KeyBinding {
  if (typeof value !== "object" || value === null) return false;
  const { key, action, args } = value as Record<string, unknown>;
  return typeof key === "string" && parse(key) !== null &&
    (action === undefined || (typeof action === "string" &&
      (!action.startsWith("web.") || (webActions as readonly string[]).includes(action)))) &&
    (args === undefined || (typeof args === "object" && args !== null && !Array.isArray(args)));
}

/**
 * The newest binding of the pressed key whose action is `available`, unless a
 * newer binding turns the key off. `typing` is whether a text field has the
 * focus, which gets the keys that type a character.
 */
export function findBinding(
  bindings: readonly KeyBinding[],
  event: KeyPress,
  available: (binding: KeyBinding) => boolean,
  typing: boolean,
): KeyBinding | undefined {
  if (typing && isPrintable(event.key) && !event.ctrlKey && !event.altKey && !event.metaKey) return undefined;
  const found = bindings.findLast((binding) => {
    const key = parse(binding.key);
    return key !== null && matches(key, event) && (!binding.action || available(binding));
  });
  return found?.action ? found : undefined;
}

/** A key as the page shows it, such as `Ctrl+M`. */
export function keyLabel(spec: string): string {
  const key = parse(spec);
  if (!key) return spec;
  const base = key.base === " " ? "Space" : isLetter(key.base) ? key.base.toUpperCase() : key.base.replace("Arrow", "");
  const held = modifierNames.filter((name) => key.held.has(name)).map((name) => name[0]!.toUpperCase() + name.slice(1));
  return [...held, base].join("+");
}

/** The label of the newest key that runs `action`, or an empty string. */
export function labelFor(bindings: readonly KeyBinding[], action: string): string {
  const binding = bindings.findLast((item, i) => item.action === action &&
    !bindings.slice(i + 1).some((newer) => newer.action !== action && keyLabel(newer.key) === keyLabel(item.key)));
  return binding ? keyLabel(binding.key) : "";
}
