import { footerParts, type FooterPart } from "../options.ts";
import { partName } from "../footer/value.ts";

/** `parts` with the part at `from`, or a new part, at `to`. Without `to` the part is gone. */
export function placePart(parts: FooterPart[], part: FooterPart, from: number | null, to: number | null): FooterPart[] {
  const next = [...parts];
  if (to !== null) next.splice(to, 0, part);
  if (from !== null) next.splice(to !== null && to <= from ? from + 1 : from, 1);
  return next;
}

/** A spacer and the parts that `parts` does not hold yet: the known ones, then the given script variables. */
export function unusedParts(parts: FooterPart[], variables: string[]): string[] {
  const used = new Set(parts.map(partName));
  return [...Object.keys(footerParts), ...variables.map((name) => `var.${name}`)].filter(
    (name) => name === "spacer" || !used.has(name),
  );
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
