import { error } from "@sveltejs/kit";
import { env } from "cloudflare:workers";
import { diffLines, type Digest } from "#lib/digest.ts";
import { renderSummary } from "#lib/summary.ts";

export const prerender = false;

export const load = async ({ params }) => {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(params.date)) error(404, "no such day");
  const digest = await env.DIGESTS.get<Digest>(`digest:${params.date}`, "json");
  if (digest === null) error(404, "no summary for this day");
  return {
    date: digest.date,
    summary: renderSummary(digest.summary),
    structure: diffLines(digest.diff),
    commits: digest.commits.map(({ id, subject }) => ({ id, subject })),
  };
};
