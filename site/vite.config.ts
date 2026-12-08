import { execFileSync } from "node:child_process";
import { resolve } from "node:path";
import adapter from "@sveltejs/adapter-cloudflare";
import { sveltekit } from "@sveltejs/kit/vite";
import { defineConfig } from "vite";

function currentCommit() {
  if (process.env.JIG_COMMIT) return process.env.JIG_COMMIT;
  try {
    return execFileSync("git", ["rev-parse", "HEAD"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch {
    return "master";
  }
}

const commit = currentCommit();
const facts = resolve(process.env.JIG_FACTS ?? "../zig-out/review/facts.json");

export default defineConfig({
  plugins: [sveltekit({ adapter: adapter(), paths: { base: "/docs" } })],
  define: { __COMMIT__: JSON.stringify(commit) },
  resolve: { alias: { $facts: facts } },
});
