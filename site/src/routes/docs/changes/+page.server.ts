import { env } from "cloudflare:workers";
import { digestSentence, type Digest, type IndexEntry } from "#lib/digest.ts";

export const prerender = false;

export const load = async () => {
  const index = (await env.DIGESTS.get<IndexEntry[]>("index", "json")) ?? [];
  const legacy = index.filter(({ summary }) => summary === undefined).map(({ date }) => `digest:${date}`);
  const summaries = new Map<string, string>();
  for (let i = 0; i < legacy.length; i += 100) {
    const digests = await env.DIGESTS.get<Pick<Digest, "summary">>(legacy.slice(i, i + 100), "json");
    for (const [key, digest] of digests) {
      if (digest) summaries.set(key, digestSentence(digest.summary));
    }
  }
  return {
    digests: index.map(({ date, commits, summary }) => ({
      date,
      commits,
      summary: summary ?? summaries.get(`digest:${date}`),
    })),
  };
};
