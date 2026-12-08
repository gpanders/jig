import { WorkflowEntrypoint, type WorkflowEvent, type WorkflowStep } from "cloudflare:workers";
import {
  diffFacts,
  newCommits,
  prompt,
  replyText,
  system,
  type Commit,
  type Digest as Stored,
  type IndexEntry,
  type Last,
} from "../src/lib/digest.ts";
import type { Facts } from "../src/lib/map.ts";

const model = "@cf/deepseek-ai/deepseek-v4.1-flash-1017";
const maxCommits = 30;
const maxInput = 24_000;
const maxOutput = 16_000;
const maxIndex = 400;

async function asset<T>(env: Env, path: string): Promise<T> {
  const response = await env.ASSETS.fetch(`https://assets.invalid/docs/${path}`);
  if (!response.ok) throw new Error(`${path}: ${response.status}`);
  return (await response.json()) as T;
}

/** Writes one digest of the commits on master since the last digest. */
export class Digest extends WorkflowEntrypoint<Env, { date: string }> {
  async run(event: WorkflowEvent<{ date: string }>, step: WorkflowStep) {
    const date = event.payload.date;
    const build = await step.do("read the build", async () => ({
      commits: await asset<Commit[]>(this.env, "commits.json"),
      facts: await asset<Facts>(this.env, "facts.json"),
    }));
    const last = await step.do("read the last digest", async () => this.env.DIGESTS.get<Last>("last", "json"));

    const commits = newCommits(build.commits, last?.commit, maxCommits);
    if (commits.length === 0) return { date, commits: 0 };
    const diff = diffFacts(last?.facts ?? build.facts, build.facts);

    const summary = await step.do(
      "summarize",
      { retries: { limit: 2, delay: "1 minute", backoff: "exponential" }, timeout: "5 minutes" },
      async () => {
        const output = await this.env.AI.run(model, {
          messages: [
            { role: "system", content: system },
            { role: "user", content: prompt(commits, diff, maxInput) },
          ],
          max_tokens: maxOutput,
          reasoning_effort: "high",
        });
        return replyText(output);
      },
    );

    await step.do("store", async () => {
      const digest: Stored = { date, from: last?.commit, to: commits[0].id, commits, diff, summary };
      await this.env.DIGESTS.put(`digest:${date}`, JSON.stringify(digest));
      const index = (await this.env.DIGESTS.get<IndexEntry[]>("index", "json")) ?? [];
      const entry: IndexEntry = { date, commits: commits.length, subject: commits[0].subject };
      const kept = [entry, ...index.filter((item) => item.date !== date)].slice(0, maxIndex);
      await this.env.DIGESTS.put("index", JSON.stringify(kept));
      await this.env.DIGESTS.put("last", JSON.stringify({ commit: commits[0].id, facts: build.facts } satisfies Last));
    });
    return { date, commits: commits.length };
  }
}
