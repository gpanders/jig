import { defineConfig } from "vite";
import { svelte } from "@sveltejs/vite-plugin-svelte";

// The dev server forwards everything except the UI's own files to a running
// `jig web`, so the page talks to a real core.
const jig = process.env.JIG_WEB ?? "http://127.0.0.1:7419";
const proxied = ["/rpc", "/events", "/sessions", "/status", "/reload", "/upload", "/open"];

export default defineConfig({
  plugins: [svelte({ compilerOptions: { css: "injected" } })],
  build: {
    modulePreload: false,
    rolldownOptions: {
      output: { entryFileNames: "app.js", chunkFileNames: "[name].js", assetFileNames: "[name][extname]" },
    },
  },
  server: { proxy: Object.fromEntries(proxied.map((path) => [path, { target: jig, changeOrigin: true }])) },
});
