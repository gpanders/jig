# Web UI

A reference UI for jig in a browser, built into `jig web`. It talks to cores strictly over the protocol, so it shows where the core assumes the TUI or one attached UI.

## Run

```sh
jig web
jig web --port 7419 --token-file ~/.local/state/jig/web-token
jig web -- --model fake --no-session
```

`jig web` listens on `127.0.0.1` and prints a URL with a token. Open the URL to attach to any live core on the machine, resume a saved session, or start a new session on demand. Arguments after `--` are passed to cores spawned on demand.

To scope `jig web` to a single session or core socket (exiting automatically when that core stops):

```sh
jig web --attach <session-id> --port 0
jig web --attach unix:///path/to/sock --port 0
```

- `--port PORT` sets the port (default `7419`, `0` picks a free port).
- `--attach TARGET` attaches to a session ID (connecting to a live core or resuming it from disk) or a core socket (`unix://PATH`), and exits once that core stops.
- `--jig PATH` sets the jig binary used when spawning cores. Defaults to the running `jig` executable.
- `--token-file PATH` reads or generates the auth token in a private (`0600`) file so the URL stays stable across restarts. `JIG_WEB_TOKEN` also supplies a token.
- `--assets-dir DIR` serves `index.html`, `app.js`, and `vendor/` from `DIR` instead of the embedded files.

To launch the web UI from a running Jig session's command palette, copy `examples/web/init.lua` into your configuration directory as `web.lua` and add `require("web")` to `init.lua`.

The sidebar lists the sessions in the current directory, or in all directories. Click a session to open it in the tab. A dot shows the state of each session with a live core: blue while an agent works, orange while it waits for you, red after a run fails and green when it is idle. The current activity shows under the name. If the session has a live core, the tab attaches to that core. If not, the proxy starts `jig serve --stdio --session ID` in the session's directory. Drag the sidebar's right edge to resize it, or double-click the edge to reset its width. The `+` button starts a new session in a new core. The open session's child agents show under it as a tree, which its arrow folds. Click an agent to see its transcript. Prompts, actions, Stop, the model, the thinking level and the title then go to that agent. The URL's fragment holds the session's ID, so a reload or a copied link opens the same session.

The command palette lists the core's actions and the page's commands, such as a new session, a model or a thinking level. Open it with Ctrl+K, Ctrl+Shift+P (Cmd on macOS) or the `>_` icon. Type to filter the list. Press Enter to run the selected command.

The settings menu (the gear icon) sets the theme, the reply font, light or dark, and how tool calls, thinking and timestamps show. The browser keeps the theme, the font and the light or dark choice.

The fake model has scripts for UI work: `ping`, `tools`, `sleep`, `slow`, `agent` and `$ COMMAND`. The `tools` script writes `fake.txt` in the working directory. The `agent` script starts a child agent that runs `slow`.

## How it connects

- The browser reads core messages from `/events` as server-sent events (gzip-compressed when accepted).
- The browser sends each request as a POST to `/rpc`.
- The browser reads saved and live sessions from `/sessions`.
- Opening a URL with a session ID in the fragment connects straight to `/events?session=ID&attach=PARAMS&limit=120`. The proxy opens the saved session on demand and sends `attach` with the UI's parameters, `subscribe`, and paginated `replay`. Switching or creating a session POSTs to `/open` first and then opens `/events` the same way.
- Each browser tab is a separate UI on its core's socket, so several tabs can be open at once on the same or different sessions.
- When the core restarts, each tab reconnects and attaches to the new core.
- In the prompt box, press `Enter` to send, `Shift+Enter` for a newline, and `Alt+Enter` to interrupt an active run and send immediately.
- On a touch screen, `Enter` adds a newline. Tap the send button to send.
- A prompt sent during a run waits in a queue and shows dimmed above the prompt box. `Send now` interrupts the run and sends it. The pencil button puts it back in the prompt box.
- `/events`, `/rpc`, `/open`, `/sessions`, `/status`, `/upload`, and `/reload` need the token. All requests need a `Host` of `127.0.0.1` or `localhost`. Without these checks, any web page could send prompts to the agent.
- Reload from Settings or the command palette restarts the active core and reloads `jig web` in-place with the same port and token, then refreshes the page. Sending `SIGHUP` to `jig web` also reloads the proxy in-place and refreshes connected tabs.
- Paste, drag-and-drop, or attach images from the composer. `/upload` saves each image to a private temporary directory and prepends its path to the prompt so the agent can inspect it with `read`.

## Changing the web UI

The web UI is a Svelte and TypeScript app in `src/web`. The build installs the packages with pnpm and runs Vite with Node.js. The `jig` binary embeds the result and does not need Node.js to run. mise installs Node.js. Node.js's corepack installs the pnpm version named in `src/web/package.json`.

- `mise run web-dev` serves the UI at `http://localhost:5173` and reloads it on every change. It sends the other requests to `jig web` on port `7419`. Set `JIG_WEB` to use another address. Open the page with the token of `jig web`: `http://localhost:5173/?token=TOKEN`.
- `mise run lint` type-checks the UI.
- `src/web/src/transcript/model.svelte.ts` turns transcript messages into reactive items. Svelte components show them. A replay shows the latest messages first. Older items build when you scroll up.
- `src/web/src/protocol.ts` holds the protocol's TypeScript types. A test generates them from the Zig types. Run `mise run web-types` after a change to the protocol.

## Vendored libraries

Markdown and syntax highlighting use local copies in `src/web/public/vendor/` embedded into the binary with no network requests at run time:

- `src/web/public/vendor/highlight.min.js` (`highlight.js` 11.11.1, BSD-3-Clause in `highlight.js.LICENSE`)
- `src/web/public/vendor/zig.min.js` (`highlightjs-zig` 1.0.2, MIT in `zig.LICENSE`)
- `src/web/public/vendor/markdown-it.min.js` (`markdown-it` 14.1.0, MIT in `markdown-it.LICENSE`)

## Test

```sh
mise run test-web
```
