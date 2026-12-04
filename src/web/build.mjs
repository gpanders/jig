// Builds the web UI into the directory named by the first argument and writes
// a gzipped copy of each file next to it. Installs the packages first when
// pnpm-lock.yaml is newer than the installed ones.
import { spawnSync } from "node:child_process";
import { readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { gzipSync } from "node:zlib";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const out = resolve(process.argv[2]);

const modified = (path) => statSync(resolve(here, path), { throwIfNoEntry: false })?.mtimeMs ?? 0;
if (modified("node_modules/.pnpm/lock.yaml") < modified("pnpm-lock.yaml")) {
  const pnpm = spawnSync("corepack", ["pnpm", "install", "--frozen-lockfile"], {
    cwd: here,
    stdio: ["ignore", "pipe", "pipe"],
    env: { ...process.env, COREPACK_ENABLE_DOWNLOAD_PROMPT: "0" },
    shell: process.platform === "win32",
  });
  // The build system shows any output on stderr as a warning, so the output
  // of a successful install stays hidden.
  if (pnpm.status !== 0) {
    process.stderr.write(pnpm.stdout ?? "");
    process.stderr.write(pnpm.stderr ?? "");
    process.exit(pnpm.status ?? 1);
  }
}

const { build } = await import("vite");
await build({
  root: here,
  configFile: resolve(here, "vite.config.js"),
  logLevel: "warn",
  build: { outDir: out, emptyOutDir: true },
});

for (const name of readdirSync(out, { recursive: true })) {
  const path = join(out, name);
  if (!statSync(path).isFile()) continue;
  const gzip = gzipSync(readFileSync(path), { level: 9 });
  // An unknown OS in the header keeps the output the same on every platform.
  gzip[9] = 255;
  writeFileSync(`${path}.gz`, gzip);
}
