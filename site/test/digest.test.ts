import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { registerHooks } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import assert from "node:assert/strict";
import { diffFacts, newCommits, prompts, replyText, type HistoryCommit } from "../src/lib/digest.ts";
import type { Facts } from "../src/lib/map.ts";
import { parseLog, readCommits } from "../commits.ts";

const hooks = registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === "cloudflare:workers") {
      return {
        url: "data:text/javascript,export const env = {}; export class WorkflowEntrypoint {}",
        shortCircuit: true,
      };
    }
    return nextResolve(specifier, context);
  },
});
const { Digest } = await import(new URL("../worker/digest.ts", import.meta.url).href);
const { load } = await import("../src/routes/docs/changes/+page.server.ts");
const { env } = await import("cloudflare:workers");
hooks.deregister();

const commit = (id: string, subject = `Change ${id}`, body = "", parents: string[] = []): HistoryCommit => ({
  parents,
  id,
  date: "2026-12-08T00:00:00Z",
  subject,
  body,
});

const before: Facts = {
  imports: {
    layers: [
      { name: "base", may_import: [] },
      { name: "core", may_import: ["base"] },
    ],
    exceptions: [{ from: "core/a.zig", to: "net" }],
    links: [{ from: "core", to: "base", imports: 3 }],
  },
  files: [
    { path: "base/a.zig", lines: 100, tests: 40 },
    { path: "core/a.zig", lines: 200, tests: 50 },
    { path: "core/b.zig", lines: 10, tests: 0 },
  ],
};

const after: Facts = {
  imports: {
    layers: [
      { name: "base", may_import: [] },
      { name: "core", may_import: ["base", "net"] },
      { name: "net", may_import: ["base"] },
    ],
    exceptions: [],
    links: [
      { from: "core", to: "base", imports: 5 },
      { from: "core", to: "net", imports: 1 },
    ],
  },
  files: [
    { path: "base/a.zig", lines: 100, tests: 40 },
    { path: "core/a.zig", lines: 260, tests: 70 },
    { path: "net/http.zig", lines: 300, tests: 90 },
  ],
};

const last = commit("previous-tip");

function history(count: number, body = "") {
  return Array.from({ length: count }, (_, i) => {
    const id = (1_000_000_000 + i).toString(36).padStart(8, "0");
    return commit(id, `Subject [${i}]`, `Body [${i}] ${body} End [${i}]`);
  });
}

for (const count of [0, 30, 31, 73]) {
  test(`the range contains all ${count} commits in order`, () => {
    const commits = history(count);
    assert.deepEqual(newCommits([...commits, last], last.id), commits);
    assert.deepEqual(newCommits(commits, undefined), commits);
  });
}

test("a prior tip missing from deployed history fails", () => {
  assert.throws(() => newCommits(history(31), last.id), /previous-tip/);
});

test("a merge includes commits from a branch that diverged before the previous tip", () => {
  const base = commit("base");
  const prior = commit("prior", "", "", [base.id]);
  const branch = commit("branch", "", "", [base.id]);
  const merge = commit("merge", "", "", [prior.id, branch.id]);
  assert.deepEqual(newCommits([merge, prior, branch, base], prior.id), [merge, branch]);
});

test("the facts diff lists added and removed import links between modules", () => {
  const diff = diffFacts(before, after);
  assert.deepEqual(diff.links.added, [{ from: "core", to: "net" }]);
  assert.deepEqual(diff.links.removed, []);
});

test("the facts diff lists changed layer rules and exceptions", () => {
  const diff = diffFacts(before, after);
  assert.deepEqual(diff.layers, [
    { name: "core", added: ["net"], removed: [] },
    { name: "net", added: ["base"], removed: [] },
  ]);
  assert.deepEqual(diff.exceptions.added, []);
  assert.deepEqual(diff.exceptions.removed, [{ from: "core/a.zig", to: "net" }]);
});

test("the facts diff lists added and removed files", () => {
  const diff = diffFacts(before, after);
  assert.deepEqual(diff.files.added, ["net/http.zig"]);
  assert.deepEqual(diff.files.removed, ["core/b.zig"]);
});

test("the facts diff lists the modules whose line counts changed", () => {
  const diff = diffFacts(before, after);
  assert.deepEqual(diff.modules, [
    { name: "core", lines: [210, 260], tests: [50, 70] },
    { name: "net", lines: [0, 300], tests: [0, 90] },
  ]);
});

test("identical facts have an empty diff", () => {
  const diff = diffFacts(after, after);
  assert.deepEqual(diff, {
    links: { added: [], removed: [] },
    layers: [],
    exceptions: { added: [], removed: [] },
    files: { added: [], removed: [] },
    modules: [],
  });
});

test("prompts include each commit subject and complete body across batches", () => {
  const commits = history(73, "x".repeat(2000));
  const inputs = [...prompts(commits, diffFacts(before, after), 8000)];
  assert.ok(inputs.length > 1);
  assert.ok(inputs.every((input) => input.length <= 8000));
  assert.match(inputs.join("\n"), /core -> net/);
  const subjects = [...inputs.join("\n").matchAll(/^- \S+ Subject \[(\d+)\]$/gm)];
  assert.deepEqual(subjects.map((match) => Number(match[1])), commits.map((_, i) => i));
  for (const { body } of commits) assert.ok(inputs.some((input) => input.includes(body)));
});

test("prompts split a commit message that cannot fit in a single input", () => {
  const body = "😀".repeat(3000);
  const inputs = [...prompts([commit("a", "Add a cache", body)], diffFacts(after, after), 801)];
  const text = inputs.join("\n");
  assert.ok(inputs.every((input) => input.length <= 801));
  assert.equal(text.match(/😀/gu)?.length, 3000);
});

test("a git log in the commit format parses into commits", () => {
  const log = ["a1", "b2 c3", "2026-12-08T01:00:00Z", "Add a cache", "The cache holds records.\n",
    "b2", "", "2026-12-07T01:00:00Z", "Fix a typo", "", ""].join("\0");
  assert.deepEqual(parseLog(log), [
    { id: "a1", parents: ["b2", "c3"], date: "2026-12-08T01:00:00Z", subject: "Add a cache", body: "The cache holds records." },
    { id: "b2", parents: [], date: "2026-12-07T01:00:00Z", subject: "Fix a typo", body: "" },
  ]);
});

test("deployed history includes every commit even from a shallow checkout", () => {
  const dir = mkdtempSync(join(tmpdir(), "jig-digest-test-"));
  try {
    const source = join(dir, "source");
    const shallow = join(dir, "shallow");
    const git = (...args: string[]) => execFileSync("git", args, { cwd: dir, encoding: "utf8" }).trim();
    git("init", "-q", "-b", "master", source);
    const tree = execFileSync("git", ["-C", source, "mktree"], { input: "", encoding: "utf8" }).trim();
    const ids: string[] = [];
    for (let i = 0; i < 205; i += 1) {
      const parent = ids[0] ? ["-p", ids[0]] : [];
      ids.unshift(git("-C", source, "-c", "user.name=Test", "-c", "user.email=test@example.com",
        "-c", "commit.gpgsign=false", "commit-tree", tree, ...parent, "-m", `Change ${i}`));
    }
    git("-C", source, "update-ref", "refs/heads/master", ids[0]);
    git("clone", "-q", "--depth=1", `file://${source}`, shallow);
    assert.deepEqual(readCommits(source, source, ids[0]).map(({ id }) => id), ids);
    assert.deepEqual(readCommits(shallow, source, ids[0]).map(({ id }) => id), ids);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

function workflow(commits: HistoryCommit[], reply: (call: number) => Record<string, unknown>, failWrite?: string) {
  const messages: string[] = [];
  const initial = JSON.stringify({ commit: last.id, facts: before });
  const kv = new Map([["last", initial]]);
  const writes: string[] = [];
  const digest = Object.assign(new Digest(), {
    env: {
      ASSETS: {
        fetch: async (url: string) => Response.json(url.endsWith("commits.json") ? commits : after),
      },
      AI: {
        run: async (_model: string, request: { messages: { content: string }[] }) => {
          messages.push(request.messages[1].content);
          return reply(messages.length);
        },
      },
      DIGESTS: {
        get: async (key: string) => JSON.parse(kv.get(key) ?? "null"),
        put: async (key: string, value: string) => {
          if (key === failWrite) throw new Error("KV write failed");
          kv.set(key, value);
          writes.push(key);
        },
      },
    },
  });
  const date = "2026-12-23";
  const step = { do: async (_name: string, ...args: unknown[]) => (args.at(-1) as () => unknown)() };
  const run = () => digest.run({ payload: { date } }, step);
  return { run, date, messages, initial, kv, writes };
}

test("the workflow summarizes every batch, stores the full range, then advances the cursor", async () => {
  const commits = history(73, "x".repeat(8000));
  const headline = "Faster startup and broader test coverage";
  const summary = "The startup fixes reduce work before the first frame.\n\n## Fixes\n\n- Fix startup.";
  const { run, date, messages, kv, writes } = workflow([...commits, last], (call) => ({
    response: call <= 3 ? `Batch summary ${call}.` : `Headline: **${headline}**\n\n${summary}`,
  }));
  assert.deepEqual(await run(), { date, commits: commits.length });
  const inputs = messages.slice(0, -1);
  assert.ok(inputs.length > 1);
  for (const { body } of commits) assert.equal(inputs.filter((input) => input.includes(body)).length, 1);
  for (const n of [1, 2, 3]) assert.ok(messages.at(-1)?.includes(`Batch summary ${n}.`));
  assert.deepEqual(writes, [`digest:${date}`, "index", "last"]);
  const stored = JSON.parse(kv.get(`digest:${date}`)!);
  assert.equal(stored.summary, summary);
  assert.equal(stored.from, last.id);
  assert.equal(stored.to, commits[0].id);
  assert.deepEqual(stored.commits.map(({ id }: { id: string }) => id), commits.map(({ id }) => id));
  assert.deepEqual(JSON.parse(kv.get("index")!), [{ date, commits: commits.length, headline }]);
  assert.equal(JSON.parse(kv.get("last")!).commit, commits[0].id);
});

test("the workflow processes no model input when the deployed tip is unchanged or missing", async () => {
  const unchanged = workflow([last], () => ({}));
  assert.deepEqual(await unchanged.run(), { date: unchanged.date, commits: 0 });
  const missing = workflow(history(31), () => ({}));
  await assert.rejects(missing.run(), /previous-tip/);
  for (const { messages, writes, kv, initial } of [unchanged, missing]) {
    assert.deepEqual(messages, []);
    assert.deepEqual(writes, []);
    assert.equal(kv.get("last"), initial);
  }
});

test("an incomplete batch, incomplete merge, or failed digest write leaves the cursor unchanged", async () => {
  const commits = [...history(73, "x".repeat(8000)), last];
  for (const failure of [2, 4, 0]) {
    const { run, date, kv, initial, writes } = workflow(commits, (call) => ({
      choices: [{ message: { content: "Summary." }, finish_reason: call === failure ? "length" : "stop" }],
    }), failure === 0 ? "digest:2026-12-23" : undefined);
    await assert.rejects(run(), /incomplete|KV write failed/);
    assert.equal(kv.get("last"), initial);
    assert.equal(kv.has(`digest:${date}`), false);
    assert.deepEqual(writes, []);
  }
});

test("the Changes index displays headlines and converts older Markdown excerpts to text", async () => {
  const entries = [
    { date: "2026-12-23", commits: 31, headline: "Faster startup" },
    { date: "2026-12-22", commits: 30, subject: "Fix a typo" },
    { date: "2026-12-21", commits: 30, subject: "Update Zig" },
    { date: "2026-12-20", commits: 25, summary: "**Replay** uses `Core.spawn`." },
  ];
  Object.assign(env, {
    DIGESTS: {
      get: async (keys: string | string[]) => {
        if (keys === "index") return entries;
        assert.deepEqual(keys, ["digest:2026-12-22", "digest:2026-12-21"]);
        return new Map([
          ["digest:2026-12-22", { summary: "Jig adds `ctx.vars` to [**remote sessions**](https://example.com). It also fixes replay." }],
          ["digest:2026-12-21", null],
        ]);
      },
    },
  });
  assert.deepEqual(await load(), {
    digests: [
      entries[0],
      { date: "2026-12-22", commits: 30, headline: "Jig adds ctx.vars to remote sessions." },
      { date: "2026-12-21", commits: 30, headline: undefined },
      { date: "2026-12-20", commits: 25, headline: "Replay uses Core.spawn." },
    ],
  });
});

test("the reply text comes from a chat completion or a plain response", () => {
  assert.equal(replyText({ choices: [{ message: { content: "Summary." } }] }), "Summary.");
  assert.equal(replyText({ response: "Summary." }), "Summary.");
  assert.throws(() => replyText({ choices: [] }), /no reply text/);
});
