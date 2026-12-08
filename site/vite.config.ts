import { execFileSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import adapter from "@sveltejs/adapter-cloudflare";
import { sveltekit } from "@sveltejs/kit/vite";
import { defineConfig, type Plugin } from "vite";
import { readCommits } from "./commits.ts";
import { loadPages } from "./pages.ts";
import { blobAt, repo } from "./src/lib/links.ts";

function currentCommit() {
  if (process.env.JIG_COMMIT) return process.env.JIG_COMMIT;
  try {
    return execFileSync("git", ["rev-parse", "HEAD"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch {
    try {
      return execFileSync("jj", ["log", "-r", "@-", "-T", "commit_id", "--no-graph", "--limit", "1"], {
        encoding: "utf8",
        stdio: ["ignore", "pipe", "ignore"],
      }).trim();
    } catch {
      return "master";
    }
  }
}

const base = "/docs";
const commit = currentCommit();
const facts = resolve(process.env.JIG_FACTS ?? "../zig-out/review/facts.json");
const content = resolve("content");
const source = resolve("../src");

function pages(): Plugin {
  const id = "$pages";
  const resolved = `\0${id}`;
  return {
    name: "jig-pages",
    resolveId: (name) => (name === id ? resolved : undefined),
    load(name) {
      if (name !== resolved) return;
      const loaded = loadPages(content, base, {
        read: (path) => {
          const file = resolve(source, path);
          return existsSync(file) ? readFileSync(file, "utf8") : undefined;
        },
        blob: (path, line) => blobAt(commit, path, line),
      });
      return `export default ${JSON.stringify(loaded)};`;
    },
    handleHotUpdate({ file, server }) {
      if (!file.startsWith(content)) return;
      const module = server.moduleGraph.getModuleById(resolved);
      if (module) server.moduleGraph.invalidateModule(module);
      server.ws.send({ type: "full-reload" });
    },
  };
}

function commits(): Plugin {
  const id = "$commits";
  const resolved = `\0${id}`;
  return {
    name: "jig-commits",
    resolveId: (name) => (name === id ? resolved : undefined),
    load(name) {
      if (name !== resolved) return;
      return `export default ${JSON.stringify(readCommits(resolve(".."), repo, commit, 200))};`;
    },
  };
}

export default defineConfig({
  plugins: [pages(), commits(), sveltekit({ adapter: adapter({ platformProxy: { remoteBindings: false } }), paths: { base } })],
  define: { __COMMIT__: JSON.stringify(commit) },
  resolve: { alias: { $facts: facts } },
});
