import { WorkflowEntrypoint, type WorkflowEvent, type WorkflowStep } from "cloudflare:workers";
import {
  batchInputs,
  diffFacts,
  newCommits,
  prompts,
  replyText,
  system,
  type Commit,
  type Digest as Stored,
  type HistoryCommit,
  type IndexEntry,
  type Last,
} from "../src/lib/digest.ts";
import type { Facts } from "../src/lib/map.ts";
import { splitDigest } from "../src/lib/summary.ts";

const model = "@cf/deepseek-ai/deepseek-v4.1-flash-1017";
const maxInput = 240_000;
const maxOutput = 16_000;
const maxIndex = 400;

async function asset(env: Env, path: string): Promise<ReadableStream<Uint8Array>> {
  const response = await env.ASSETS.fetch(`https://assets.invalid/docs/${path}`);
  if (!response.ok || response.body === null) throw new Error(`${path}: ${response.status}`);
  return response.body;
}

/** Writes one digest of the commits on master since the last digest. */
export class Digest extends WorkflowEntrypoint<Env, { date: string }> {
  async run(event: WorkflowEvent<{ date: string }>, step: WorkflowStep) {
    const date = event.payload.date;
    const history = await step.do("read commit history", () => asset(this.env, "commits.json"));
    const last = await step.do("read the last digest", async () => this.env.DIGESTS.get<Last>("last", "json"));

    const commits: Commit[] = newCommits(await new Response(history).json<HistoryCommit[]>(), last?.commit)
      .map(({ id, date, subject, body }) => ({ id, date, subject, body }));
    if (commits.length === 0) return { date, commits: 0 };
    const facts = await step.do("read build facts", async () =>
      new Response(await asset(this.env, "facts.json")).json<Facts>(),
    );
    const diff = diffFacts(last?.facts ?? facts, facts);

    const summarize = (name: string, input: string, instructions: string) => step.do(
      name,
      { retries: { limit: 2, delay: "1 minute", backoff: "exponential" }, timeout: "5 minutes" },
      async () => replyText(await this.env.AI.run(model, {
        messages: [
          { role: "system", content: instructions },
          { role: "user", content: input },
        ],
        max_tokens: maxOutput,
        reasoning_effort: "high",
      })),
    );
    let summaries: string[] = [];
    for (const input of prompts(commits, diff, maxInput)) {
      summaries.push(await summarize(`summarize batch ${summaries.length + 1}`, input, system));
    }
    for (let round = 1; summaries.length > 1; round += 1) {
      const groups = [...batchInputs(summaries, maxInput)];
      if (groups.length >= summaries.length) throw new Error("digest summaries are too large to combine");
      summaries = [];
      for (const input of groups) {
        summaries.push(await summarize(
          `combine summaries ${round}.${summaries.length + 1}`,
          input,
          system + "\nCombine these partial release notes into one daily digest. Keep distinct changes and their commit links.",
        ));
      }
    }
    const { headline, summary } = splitDigest(summaries[0]);

    await step.do("store", async () => {
      const digest: Stored = { date, from: last?.commit, to: commits[0].id, commits, summary };
      await this.env.DIGESTS.put(`digest:${date}`, JSON.stringify(digest));
      const index = (await this.env.DIGESTS.get<IndexEntry[]>("index", "json")) ?? [];
      const entry: IndexEntry = { date, commits: commits.length, headline };
      const kept = [entry, ...index.filter((item) => item.date !== date)].slice(0, maxIndex);
      await this.env.DIGESTS.put("index", JSON.stringify(kept));
      await this.env.DIGESTS.put("last", JSON.stringify({ commit: commits[0].id, facts } satisfies Last));
    });
    return { date, commits: commits.length };
  }
}
