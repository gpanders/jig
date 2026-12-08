# Web UI

A reference UI for jig in a browser, bundled into `jig web`. It talks to cores only through the protocol and the HTTP API of `jig web`, so it shows where the core assumes the TUI or one attached UI.

## Run

```sh
jig web
```

Open the URL that `jig web` prints. [Web server](../../docs/web.md) describes the options of `jig web` and its HTTP API.

To launch the web UI from a running Jig session's command palette, copy `examples/web/init.lua` into your configuration directory as `web.lua` and add `require("web")` to `init.lua`.

## Use

The sidebar groups sessions by project (resolving jj workspaces and git worktrees to their main checkout) and lets you pin projects to the top, collapse, expand or fold (`Show more` / `Show less`), search projects and transcript contents (showing matching excerpts), or sort projects and sessions (by creation time by default for stable order, or by last update time or project name, with a reverse toggle). Hover a session to open it in a split, pin it to the top of its project, archive it from the sidebar (toggle archived sessions back into view at the bottom of the list), unload a live session, or permanently delete an inactive session. Click a session to open it in the focused pane. A dot shows the state of each session with a live core: blue while an agent works, orange while it waits for you, red after a run fails and green when it is idle. A collapsed project keeps a dot for its highest-priority live session. The current activity shows under the name, and sessions in a workspace or subdirectory show their relative path. If the session has a live core, the page attaches to that core. If not, `jig web` starts `jig serve --stdio --session ID` in the session's directory. Drag the sidebar's right edge to resize it, or double-click the edge to reset its width. The `+` button starts a new session in the current directory, each project header has its own `+` button, and the folder-plus button (or `New session in directory…` in the command palette) opens a directory picker with path completion. The open session's active child agents (running, waiting, failed, with running jobs, or currently viewed) show under it as a tree, which its arrow folds. Finished child agents collapse behind a `N finished` toggle (newest first, with `Show more` / `Show less` when expanded). Each agent has a dot and an activity line, as a session does. An agent's dot is green while it is idle with jobs running: it has no run, but a job that it started still runs, or input waits for it. The dot is gray when the agent is idle and has nothing left to do. Click an agent in the sidebar, or click the open icon on its `agent__spawn` tool call in the transcript, to show its transcript in the pane. Alt-click a session, agent, or open icon to show it in a new pane beside the pane. The URL's fragment holds the focused pane's agent ID, so a copied link opens the same session and agent.

### Panes and tabs

The page shows one pane at first. A pane shows one agent: its transcript, its queue, its background jobs, its usage and its own prompt box. Prompts, actions, Stop, the model and the thinking level in a pane go to that pane's agent. Any pane can show any agent of any session, and several panes can show the same agent. A click in a pane focuses it. The header's title and the sidebar follow the focused pane.

- The top header has buttons to split the focused pane right or down (on wide screens) and open a new tab.
- While a tab has more than one pane, each pane has a header with the agent's name, title, state (`waiting`, `running`, `failed`, `idle with jobs running`, or `idle`) and run time, and buttons to split it right or down, zoom it and close it.
- A split gives each pane an equal share. Splits in the other direction nest.
- Zoom shows the focused pane over the whole tab, until you zoom again or split.
- Closing a tab's last pane closes the tab. The last pane of the last tab does not close.
- Each tab has its own panes and focused pane. A tab bar shows while there is more than one tab: each tab's number, its focused pane's agent, a dot while an agent in it works, and a `+` button to open another tab.
- The command palette (`ctrl+k` / `cmd+k`) lists available core actions (such as `Stop` while an agent runs or has jobs) and extension actions. It also splits right or down or opens a new tab on the focused pane's agent, switches the focused pane's agent (showing each agent's state and current activity), and moves focus, closes, zooms, and switches panes and tabs.
- The layout stays after a reload of the browser tab.
- The page keeps one event stream for each session that a pane shows. It closes the stream when the last pane on that session closes.
- While the panes show more than one session, each question dialog names its session.
- On a narrow screen, a tab shows only its focused pane, with no pane header and no split or zoom commands.

The command palette lists the core's actions and the page's commands, such as a new session, session info, a model or a thinking level. Open it with Ctrl+K, Ctrl+Shift+P (Cmd on macOS) or the `>_` icon. Type to filter the list. Press Enter to run the selected command. Click the `i` icon in the header (or run `Session info` from the command palette) to view and copy the session ID, directory, journal file, socket path, process ID, message counts, and token/cost usage.

The settings menu (the gear icon) sets the theme, the reply font, light or dark, and how tool calls, thinking and timestamps show. The browser keeps the theme, the font and the light or dark choice.

- In the prompt box, press `Enter` to send, `Shift+Enter` for a newline, and `Alt+Enter` to interrupt an active run and send immediately.
- On a touch screen, `Enter` adds a newline. Tap the send button to send.
- A prompt sent during a run waits in a queue and shows dimmed above the prompt box. `Send now` interrupts the run and sends it. The pencil button puts it back in the prompt box.
- Paste, drag-and-drop, or attach images from the composer. The images go to the model with the prompt and show in the transcript.
- Inline `display` items render `text/html` and `image/svg+xml` in sandboxed iframes (`sandbox="allow-scripts"` without `allow-same-origin`) with synced theme variables, auto-sizing height (`Expand` / `Fit`), and `Open` in a sandboxed browser tab. Tool call and result boxes continue highlighting HTML as source code.
- Each browser tab is a separate UI client, so several tabs can be open at once on the same or different sessions.
- When the core restarts, each browser tab reconnects and attaches to the new core.
- Reload from Settings or the command palette restarts the active core and reloads `jig web`, then refreshes the page.

The fake model has scripts for UI work: `ping`, `tools`, `sleep`, `slow`, `agent`, `message TO TEXT`, `wait JOB` and `$ COMMAND`. The `tools` script writes `fake.txt` in the working directory. The `agent` script starts a child agent that runs `slow`. The `message` script sends `TEXT` to the agents in `TO`, for example `message 1 check again`. The `wait` script waits on job `JOB` with `job__wait`.

## Changing the web UI

The web UI is a Svelte and TypeScript app in `src/web`. The build installs the packages with pnpm and runs Vite with Node.js. The `jig` binary embeds the result and does not need Node.js to run. mise installs Node.js and pnpm.

- `mise run web-dev` serves the UI at `http://localhost:5173` and reloads it on every change. It sends the other requests to `jig web` on port `7419`. Set `JIG_WEB` to use another address. Open the page with the token of `jig web`: `http://localhost:5173/?token=TOKEN`.
- `mise run lint` type-checks the UI.
- `src/web/src/connection.svelte.ts` holds one session core's state: attach result, models, agent index, jobs, and dialogs. It maintains one subscription and feed per displayed agent and routes each message to the named agent's feed.
- `src/web/src/pane.svelte.ts` holds a pane's displayed agent, scroll state, prompt, and images. Components get their pane from `usePane()` in `src/web/src/context.ts`.
- `src/web/src/layout.ts` holds the tabs and each tab's split tree by pane number. `src/web/src/workspace.svelte.ts` holds the panes, layout, and one connection per displayed session, persisting the layout in `sessionStorage`.
- `src/web/src/transcript/model.svelte.ts` turns an agent's transcript messages into reactive items. Svelte components show them (with `src/web/src/transcript/ArtifactFrame.svelte` sandboxing interactive `display` HTML and SVG artifacts). A replay shows the latest messages first. Older items build when you scroll up.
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

The tests in `src/web/test` run with Node.js. They load the UI modules directly and drive the built UI in headless Chromium against `jig web` with the fake model. Set `CHROMIUM` to the browser executable when it is not at `/Applications/Chromium.app/Contents/MacOS/Chromium`. Without Chromium, the browser tests are skipped.
