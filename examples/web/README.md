# Web UI

A reference UI for jig in a browser, bundled into `jig web`. It talks to cores only through the protocol and the HTTP API of `jig web`, so it shows where the core assumes the TUI or one attached UI. [Web UI](../../docs/web.md) describes how to use it.

## Run

```sh
jig web
```

Open the URL that `jig web` prints. [Web UI](../../docs/web.md) describes the options of `jig web` and its HTTP API.

To launch the web UI from a running Jig session's command palette, copy `examples/web/init.lua` into your configuration directory as `web.lua` and add `require("web")` to `init.lua`.

## Fake model

Debug builds, and builds with `-Dfake-model`, include the fake model. It has scripts for UI work: `ping`, `tools`, `sleep`, `slow`, `agent`, `message TO TEXT`, `wait JOB` and `$ COMMAND`. The `tools` script writes `fake.txt` in the working directory. The `agent` script starts a child agent that runs `slow`. The `message` script sends `TEXT` to the comma-separated agent IDs (or `/N` shorthands) in `TO`, for example `message /1 check again` or `message <session id>/1 check again`. The `wait` script waits on job `JOB` with `job__wait`.

## Changing the web UI

The web UI is a Svelte and TypeScript app in `src/web`. The build installs the packages with pnpm and runs Vite with Node.js. The `jig` binary embeds the result and does not need Node.js to run. mise installs Node.js and pnpm.

- `mise run web-dev` serves the UI at `http://localhost:5173` and reloads it on every change. It sends the other requests to `jig web` on port `7419`. Set `JIG_WEB` to use another address. Open the page with the token of `jig web`: `http://localhost:5173/?token=TOKEN`.
- `mise run lint` type-checks the UI.
- `src/web/src/connection.svelte.ts` holds one session core's state: attach result, models, agent index, jobs, and dialogs. It maintains one subscription and feed per displayed agent and routes each message to the named agent's feed.
- `src/web/src/pane.svelte.ts` holds a pane's displayed agent, scroll state, prompt, and images. Components get their pane from `usePane()` in `src/web/src/context.ts`.
- `src/web/src/layout.ts` holds the tabs and each tab's split tree by pane number. `src/web/src/workspace.svelte.ts` holds the panes, layout, and one connection per displayed session, persisting the layout and drafts in `sessionStorage`, and in `localStorage` when the UI runs as an installed app.
- `src/web/src/transcript/model.svelte.ts` turns an agent's transcript messages into reactive items. Svelte components show them (with `src/web/src/transcript/ArtifactFrame.svelte` sandboxing interactive `display` HTML and SVG artifacts). A replay shows the latest messages first. Older items build when you scroll up.
- The build generates `protocol.ts` for the core and `proxy.ts` for the HTTP API in `src/web/generated/`. Import their types from `$protocol` and `$proxy`. It also compiles two WebAssembly modules from jig's Zig code to that directory:
  - `markdown.wasm` (`src/wasm/markdown.zig`) renders Markdown. `src/web/src/render.ts` loads it before the page shows.
  - `mermaid.wasm` (`src/wasm/mermaid.zig`) draws diagrams. `src/web/src/diagram.ts` loads it for the first diagram on a page.
- The site reads `protocol.json` from `site/generated/`.
- `src/web/icon.svg` is the source of the app icon. Render it to `apple-touch-icon.png` (180 px) and `icon-512.png` in `src/web/public/` after a change. It fills the whole square because the system rounds the corners.

## Vendored libraries

Syntax highlighting uses local copies in `src/web/public/vendor/` embedded into the binary with no network requests at run time:

- `src/web/public/vendor/highlight.min.js` (`highlight.js` 11.11.1, BSD-3-Clause in `highlight.js.LICENSE`)
- `src/web/public/vendor/zig.min.js` (`highlightjs-zig` 1.0.2, MIT in `zig.LICENSE`)

## Test

```sh
mise run test-web
```

The tests in `src/web/test` run with Node.js. They load the UI modules directly and drive the built UI in headless Chromium against `jig web` with the fake model. Set `CHROMIUM` to the browser executable when it is not at `/Applications/Chromium.app/Contents/MacOS/Chromium`. Without Chromium, the browser tests are skipped.
