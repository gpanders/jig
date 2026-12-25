import type { UsageReport } from "$protocol";
import type { FooterPart } from "../options.ts";
import { cacheHit, sumUsage } from "../usage.ts";

/** A run of text with the name of the color it shows in. */
export type Run = { text: string; role?: string };

const compact = new Intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 1 });

/** The name of a part, such as `cwd`, or null for fixed text. */
export function partName(part: FooterPart): string | null {
  if (typeof part === "string") return part;
  return "part" in part ? part.part : null;
}

/** The text of a usage part, or an empty string when there is nothing to show. */
export function usageText(name: string, usage: UsageReport | null | undefined): string {
  if (!usage) return "";
  const total = sumUsage(usage.session);
  const count = (value: number, unit: string) => (value > 0 ? `${compact.format(value)} ${unit}` : "");
  switch (name) {
    case "usage.cost": {
      const { usd, unpriced } = usage.cost;
      return usd || unpriced ? `$${usd.toFixed(2)}${unpriced ? "+" : ""}` : "";
    }
    case "usage.input": return count(total.input + total.cache_read + total.cache_write, "in");
    case "usage.output": return count(total.output, "out");
    case "usage.cache_hit": {
      const hit = cacheHit(total);
      return hit === null ? "" : `${Math.round(hit * 100)}% cached`;
    }
    default: return "";
  }
}

/** The runs of a variable that a script set: a plain value, a styled span, or a list of spans. */
export function variableRuns(value: unknown): Run[] {
  if (typeof value === "string") return value ? [{ text: value }] : [];
  if (typeof value === "number" || typeof value === "boolean") return [{ text: String(value) }];
  if (!Array.isArray(value)) return [];
  const [text, style] = value;
  if (typeof text === "string" && typeof style === "object" && style !== null && !Array.isArray(style)) {
    const role = (style as { role?: unknown }).role;
    return text ? [{ text, role: typeof role === "string" ? role : undefined }] : [];
  }
  return value.flatMap(variableRuns);
}
