import type { Usage } from "$protocol";

/** Adds up the usage of every model. */
export function sumUsage(session: Record<string, Usage>): Usage {
  const total: Usage = { input: 0, output: 0, cache_read: 0, cache_write: 0 };
  for (const u of Object.values(session)) {
    total.input += u.input;
    total.output += u.output;
    total.cache_read += u.cache_read;
    total.cache_write += u.cache_write;
  }
  return total;
}

/** The share of prompt tokens read from a cache, from 0 to 1. Null when there are no prompt tokens. */
export function cacheHit(usage: Usage): number | null {
  const prompt = usage.input + usage.cache_read + usage.cache_write;
  return prompt === 0 ? null : usage.cache_read / prompt;
}

export type ContextMeter = {
  percent: number;
  fill: number;
  level: "normal" | "warning" | "error";
  title: string;
};

/** Context usage summary for the horizontal meter pill. Null when the model window is unknown. */
export function contextMeter(usage: { context_tokens: number; context_window: number } | null | undefined): ContextMeter | null {
  if (!usage || usage.context_window <= 0) return null;
  const raw = Math.max(0, Math.min(100, (100 * usage.context_tokens) / usage.context_window));
  const percent = Math.round(raw);
  const fill = usage.context_tokens > 0 ? Math.max(4, raw) : 0;
  const level = raw > 90 ? "error" : raw > 70 ? "warning" : "normal";
  const k = (n: number) => `${Math.round(n / 1000)}k`;
  return {
    percent,
    fill,
    level,
    title: `Context: ${percent}% (${k(usage.context_tokens)} of ${k(usage.context_window)} tokens)`,
  };
}
