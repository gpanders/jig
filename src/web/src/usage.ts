import type { Usage } from "./protocol.ts";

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
