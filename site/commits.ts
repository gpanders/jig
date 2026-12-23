import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { HistoryCommit } from "./src/lib/digest.ts";

const format = "--format=%H%x00%P%x00%cI%x00%s%x00%b";

export function parseLog(log: string): HistoryCommit[] {
  if (!log) return [];
  const fields = log.split("\0");
  if (fields.pop() !== "" || fields.length % 5 !== 0) throw new Error("invalid commit history");
  const commits: HistoryCommit[] = [];
  for (let i = 0; i < fields.length; i += 5) {
    const [id, parents, date, subject, body] = fields.slice(i, i + 5);
    commits.push({ id, parents: parents ? parents.split(" ") : [], date, subject, body: body.trim() });
  }
  return commits;
}

const git = (args: string[]) =>
  execFileSync("git", args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], maxBuffer: 64 << 20 });

/** Reads the complete history up to the deployed tip. */
export function readCommits(dir: string, url: string, tip: string): HistoryCommit[] {
  const log = (gitDir: string[]) => parseLog(git([...gitDir, "log", "--topo-order", "-z", format, tip]));
  const checkout = ["-C", dir];
  try {
    if (git([...checkout, "rev-parse", "--is-shallow-repository"]).trim() === "false") return log(checkout);
  } catch {
  }

  const temp = mkdtempSync(join(tmpdir(), "jig-history-"));
  try {
    const clone = join(temp, "jig.git");
    git(["clone", "--quiet", "--bare", "--filter=tree:0", "--single-branch", "--branch", "master", url, clone]);
    return log(["--git-dir", clone]);
  } finally {
    rmSync(temp, { recursive: true, force: true });
  }
}
