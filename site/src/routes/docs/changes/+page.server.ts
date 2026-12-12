import { env } from "cloudflare:workers";
import type { IndexEntry } from "#lib/digest.ts";

export const prerender = false;

export const load = async () => ({
  digests: (await env.DIGESTS.get<IndexEntry[]>("index", "json")) ?? [],
});
