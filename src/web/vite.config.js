import { defineConfig } from "vite";
import { svelte } from "@sveltejs/vite-plugin-svelte";

// The dev server forwards everything except the UI's own files to a running
// `jig web`, so the page talks to a real core.
const jig = process.env.JIG_WEB ?? "http://127.0.0.1:7419";
const proxied = ["/sessions", "/status", "/reload", "/open", "/unload", "/push", "/dirs", "/search", "/doc/"];

export default defineConfig({
  plugins: [svelte({ compilerOptions: { css: "injected" } })],
  build: {
    modulePreload: false,
    rolldownOptions: {
      input: { app: "index.html", docs: "docs.html" },
      output: { entryFileNames: "[name].js", chunkFileNames: "[name].js", assetFileNames: "[name][extname]" },
    },
  },
  server: { proxy: {
    ...Object.fromEntries(proxied.map((path) => [path, { target: jig, changeOrigin: true }])),
    "/connect": { target: jig, changeOrigin: true, ws: true },
  } },
});
