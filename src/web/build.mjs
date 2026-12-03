// Builds the web UI into the directory named by the first argument. Installs
// the packages first when pnpm-lock.yaml is newer than the installed ones.
import { spawnSync } from "node:child_process";
import { statSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const out = resolve(process.argv[2]);

const modified = (path) => statSync(resolve(here, path), { throwIfNoEntry: false })?.mtimeMs ?? 0;
if (modified("node_modules/.pnpm/lock.yaml") < modified("pnpm-lock.yaml")) {
  const pnpm = spawnSync("corepack", ["pnpm", "install", "--frozen-lockfile"], {
    cwd: here,
    stdio: ["ignore", 2, 2],
    env: { ...process.env, COREPACK_ENABLE_DOWNLOAD_PROMPT: "0" },
    shell: process.platform === "win32",
  });
  if (pnpm.status !== 0) process.exit(pnpm.status ?? 1);
}

const { build } = await import("vite");
await build({
  root: here,
  configFile: resolve(here, "vite.config.js"),
  logLevel: "warn",
  build: { outDir: out, emptyOutDir: true },
});
