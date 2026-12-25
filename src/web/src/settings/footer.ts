import type { Footer, FooterPart } from "../options.ts";
import { footerParts } from "../options.ts";
import { partName } from "../footer/value.ts";

export type Side = keyof Footer;
export type Place = { side: Side; index: number };

/** The footer with the part at `from`, or a new part, at `to`. Without `to` the part is gone. */
export function placePart(footer: Footer, part: FooterPart, from: Place | null, to: Place | null): Footer {
  const next: Footer = { left: [...footer.left], right: [...footer.right] };
  let index = to?.index ?? 0;
  if (from) {
    next[from.side].splice(from.index, 1);
    if (to && from.side === to.side && from.index < index) index -= 1;
  }
  if (to) next[to.side].splice(index, 0, part);
  return next;
}

/** The parts that `footer` does not hold yet: the known ones, then the given script variables. */
export function unusedParts(footer: Footer, variables: string[]): string[] {
  const used = new Set([...footer.left, ...footer.right].map(partName));
  return [...Object.keys(footerParts), ...variables.map((name) => `var.${name}`)].filter((name) => !used.has(name));
}

export function partLabel(part: FooterPart): string {
  const name = partName(part);
  if (name === null) return `“${(part as { text: string }).text}”`;
  return footerParts[name as keyof typeof footerParts] ?? name;
}

/** Where a part dropped at `x`, `y` goes among `chips`, which are in reading order. */
export function dropIndex(chips: { left: number; right: number; bottom: number }[], x: number, y: number): number {
  const index = chips.findIndex((chip) => y < chip.bottom && x < (chip.left + chip.right) / 2);
  if (index !== -1) return index;
  const row = chips.findLastIndex((chip) => y >= chip.bottom);
  const last = chips.findLastIndex((chip) => y < chip.bottom);
  return Math.max(row, last) + 1;
}
