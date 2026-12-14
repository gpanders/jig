import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { basename, join, resolve } from "node:path";

const here = resolve(import.meta.dirname);
const root = resolve(here, "../..");
const session = "20260101T120000-5e55a1d0";
const start = Date.UTC(2026, 0, 1, 12);

function driver(...args: string[]) {
  return execFileSync("zig", ["build", "driver", "--", ...args], { cwd: root, encoding: "utf8" }).trim();
}

function normalize(text: string, dir: string, id: string) {
  const stable = text
    .replaceAll(`${dir}/work`, "/home/ada/project")
    .replaceAll(dir, "/home/ada")
    .replaceAll(id, session);
  const times = [...stable.matchAll(/"(?:time|started_ms|ended_ms|active_ms)":(\d{13})/g)].map((m) => Number(m[1]));
  const first = Math.min(...times);
  return stable.replace(/("(?:time|started_ms|ended_ms|active_ms)":)(\d{13})/g, (_, key, ms) => `${key}${start + Number(ms) - first}`);
}

mkdirSync(join(here, "traces"), { recursive: true });

for (const script of readdirSync(here).filter((f) => f.endsWith(".jsonl"))) {
  const dir = realpathSync(mkdtempSync("/tmp/jig-trace-"));
  try {
    const id = driver(dir, "start");
    try {
      const before = join(here, "before", script);
      if (existsSync(before)) driver(dir, "record", before);
      const recorded = normalize(driver(dir, "record", join(here, script)), dir, id);
      const lines = recorded.split("\n").map((line) => JSON.parse(line));
      writeFileSync(join(here, "traces", `${basename(script, ".jsonl")}.json`), `${JSON.stringify(lines, null, 1)}\n`);
    } finally {
      driver(dir, "stop");
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}
