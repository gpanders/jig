import { execFileSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import adapter from "@sveltejs/adapter-cloudflare";
import { sveltekit } from "@sveltejs/kit/vite";
import { createHighlighter } from "shiki";
import { defineConfig, type Plugin } from "vite";
import { readCommits } from "./commits.ts";
import { explore, layout, Machine } from "./src/lib/machine.ts";
import { highlightLanguages, isHighlightLanguage, loadDocs, loadPages } from "./pages.ts";
import { blobAt, fileAt, repo } from "./src/lib/links.ts";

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
const facts = resolve(process.env.JIG_FACTS ?? "generated/facts.json");
const protocol = resolve("generated/protocol.json");
const wasm = resolve(facts, "../agent.wasm");
const content = resolve("content");
const source = resolve("../src");
const root = resolve("..");
const docsDir = resolve(root, "docs");

const highlighter = createHighlighter({ themes: ["github-light", "github-dark"], langs: [...highlightLanguages] });

/** Returns the highlighted HTML of a code block. Throws on a language that is not loaded. */
async function highlight() {
  const loaded = await highlighter;
  return (code: string, lang: string) => {
    if (!isHighlightLanguage(lang)) throw new Error(`no highlighting for ${lang}`);
    return loaded.codeToHtml(code, {
      lang,
      themes: { light: "github-light", dark: "github-dark" },
      defaultColor: "light",
    });
  };
}

const pagesContext = {
  read: (path: string) => {
    const file = resolve(source, path);
    return existsSync(file) ? readFileSync(file, "utf8") : undefined;
  },
  blob: (path: string, line?: number) => blobAt(commit, path, line),
};

const docsContext = {
  file: (path: string) => (existsSync(resolve(root, path)) ? fileAt(commit, path) : undefined),
};

function pages(): Plugin {
  const id = "$pages";
  const navId = "$pages-nav";
  const resolved = `\0${id}`;
  const navResolved = `\0${navId}`;
  return {
    name: "jig-pages",
    resolveId: (name) => (name === id ? resolved : name === navId ? navResolved : undefined),
    async load(name) {
      if (name !== resolved && name !== navResolved) return;
      const loaded = loadPages(content, `${base}/architecture`, {
        ...pagesContext,
        highlight: name === resolved ? await highlight() : undefined,
      });
      if (name === navResolved) {
        const nav = {
          sections: loaded.sections.map(({ slug, title, headings }) => ({ slug, title, headings })),
        };
        return `export default ${JSON.stringify(nav)};`;
      }
      return `export default ${JSON.stringify(loaded)};`;
    },
    handleHotUpdate({ file, server }) {
      if (!file.startsWith(content)) return;
      for (const moduleId of [resolved, navResolved]) {
        const module = server.moduleGraph.getModuleById(moduleId);
        if (module) server.moduleGraph.invalidateModule(module);
      }
      server.ws.send({ type: "full-reload" });
    },
  };
}

function docs(): Plugin {
  const id = "$docs";
  const navId = "$docs-nav";
  const resolved = `\0${id}`;
  const navResolved = `\0${navId}`;
  return {
    name: "jig-docs",
    resolveId: (name) => (name === id ? resolved : name === navId ? navResolved : undefined),
    async load(name) {
      if (name !== resolved && name !== navResolved) return;
      for (const file of readdirSync(docsDir)) this.addWatchFile(resolve(docsDir, file));
      const loaded = loadDocs(docsDir, base, {
        ...docsContext,
        highlight: name === resolved ? await highlight() : undefined,
      });
      if (name === navResolved) {
        const nav = {
          intro: { headings: loaded.intro.headings },
          pages: loaded.pages.map(({ slug, title, headings }) => ({ slug, title, headings })),
        };
        return `export default ${JSON.stringify(nav)};`;
      }
      return `export default ${JSON.stringify(loaded)};`;
    },
    handleHotUpdate({ file, server }) {
      if (!file.startsWith(docsDir)) return;
      for (const moduleId of [resolved, navResolved]) {
        const module = server.moduleGraph.getModuleById(moduleId);
        if (module) server.moduleGraph.invalidateModule(module);
      }
      server.ws.send({ type: "full-reload" });
    },
  };
}

function markdown(): Plugin {
  const id = "$markdown";
  const resolved = `\0${id}`;
  return {
    name: "jig-markdown",
    resolveId: (name) => (name === id ? resolved : undefined),
    load(name) {
      if (name !== resolved) return;
      for (const file of readdirSync(docsDir)) this.addWatchFile(resolve(docsDir, file));
      for (const file of readdirSync(content)) this.addWatchFile(resolve(content, file));
      const texts: Record<string, string> = {};
      const collect = (address: string, text: string) => {
        texts[address] = text;
      };
      loadDocs(docsDir, base, { ...docsContext, markdown: collect });
      loadPages(content, `${base}/architecture`, { ...pagesContext, markdown: collect });
      return `export default ${JSON.stringify(texts)};`;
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

function machine(): Plugin {
  const id = "$machine";
  const resolved = `\0${id}`;
  return {
    name: "jig-machine",
    resolveId: (name) => (name === id ? resolved : undefined),
    load(name) {
      if (name !== resolved) return;
      this.addWatchFile(wasm);
      const running = new Machine(new WebAssembly.Module(readFileSync(wasm)));
      const graph = explore(running, 2000);
      const chart = { graph, layout: layout(graph, running.states), events: running.events };
      return `export default ${JSON.stringify(chart)};`;
    },
  };
}

export default defineConfig({
  plugins: [pages(), docs(), markdown(), commits(), machine(), sveltekit({ adapter: adapter({ platformProxy: { remoteBindings: false } }) })],
  define: { __COMMIT__: JSON.stringify(commit) },
  resolve: {
    alias: [
      { find: "$protocol", replacement: protocol },
      { find: "$facts", replacement: facts },
      { find: /^\$agentWasm/, replacement: wasm },
      { find: /^\$outboxWasm/, replacement: resolve(facts, "../outbox.wasm") },
      { find: /^\$treeWasm/, replacement: resolve(facts, "../tree.wasm") },
      { find: /^\$journalWasm/, replacement: resolve(facts, "../journal.wasm") },
    ],
  },
  server: { fs: { allow: [".", dirname(wasm)] } },
});
