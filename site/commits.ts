import { execFileSync } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Commit } from "./src/lib/digest.ts";

const format = "--format=%H%x1f%cI%x1f%s%x1f%b";

/** Parses `git log -z` output in the commit format. */
export function parseLog(log: string): Commit[] {
  return log
    .split("\0")
    .filter((record) => record.trim().length > 0)
    .map((record) => {
      const [id, date, subject, body = ""] = record.split("\x1f");
      return { id: id.trim(), date, subject, body: body.trim() };
    });
}

const git = (args: string[]) =>
  execFileSync("git", args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], maxBuffer: 64 << 20 });

/**
 * Returns the newest `count` commits up to `tip`, newest first. Reads the
 * checkout at `dir`. When the checkout has no history, reads a partial clone
 * of `url` that holds only commits.
 */
export function readCommits(dir: string, url: string, tip: string, count: number): Commit[] {
  const log = (gitDir: string[]) => parseLog(git([...gitDir, "log", "-z", `-n${count}`, format, tip]));
  try {
    return log(["-C", dir]);
  } catch {
    const clone = join(mkdtempSync(join(tmpdir(), "jig-history-")), "jig.git");
    git(["clone", "--quiet", "--bare", "--filter=tree:0", "--single-branch", "--branch", "master", url, clone]);
    return log(["--git-dir", clone]);
  }
}
