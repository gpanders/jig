import { env } from "cloudflare:workers";
import { merge, type Record } from "#lib/bench.ts";

export const prerender = false;

const prefix = "bench:";

async function listCommits(): Promise<string[]> {
  const commits: string[] = [];
  let cursor: string | undefined;
  do {
    const page = await env.DIGESTS.list({ prefix, cursor });
    commits.push(...page.keys.map((key) => key.name.slice(prefix.length)));
    cursor = page.list_complete ? undefined : page.cursor;
  } while (cursor);
  return commits;
}

export const load = async () => {
  const history = (await env.DIGESTS.get<Record[]>("bench", "json")) ?? [];
  const known = new Set(history.map((r) => r.commit));
  const missing = (await listCommits()).filter((commit) => !known.has(commit));
  if (missing.length === 0) return { history };

  const fresh = await Promise.all(missing.map((commit) => env.DIGESTS.get<Record>(prefix + commit, "json")));
  const merged = merge(
    history,
    fresh.filter((r) => r !== null),
  );
  await env.DIGESTS.put("bench", JSON.stringify(merged)).catch(() => {});
  return { history: merged };
};
