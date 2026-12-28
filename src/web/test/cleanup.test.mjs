import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";

const owner = `
  import { spawn } from "node:child_process";
  import { mkdtempSync } from "node:fs";
  import { tmpdir } from "node:os";
  import { join } from "node:path";
  import { cleanupOf } from ${JSON.stringify(new URL("./cleanup.mjs", import.meta.url).href)};
  const root = mkdtempSync(join(tmpdir(), "jig-cleanup-"));
  const cleanup = cleanupOf(root);
  const child = cleanup.own(spawn("sleep", ["60"], { detached: true, stdio: "ignore" }));
  console.log(JSON.stringify({ root, pid: child.pid }));
  process.stdin.once("data", () => cleanup.run().then(() => process.exit()));
`;

function runs(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

for (const [name, end] of [
  ["is killed", (child) => child.kill("SIGKILL")],
  ["cleans up", (child) => child.stdin.write("end")],
]) {
  test(`the processes and the directory of a run are gone after it ${name}`, async () => {
    const child = spawn(process.execPath, ["--input-type=module", "-e", owner], { stdio: ["pipe", "pipe", "inherit"] });
    const line = await new Promise((resolve, reject) => {
      child.stdout.once("data", resolve);
      child.once("exit", () => reject(new Error("the run ended early")));
    });
    const { root, pid } = JSON.parse(line);
    assert.ok(runs(pid) && existsSync(root));
    end(child);
    for (const deadline = Date.now() + 10_000; runs(pid) || existsSync(root); await sleep(20)) {
      assert.ok(Date.now() < deadline, "the process or the directory remains");
    }
  });
}
