# Web UI

A reference UI for jig in a browser. It uses only the protocol, so it shows where the core assumes the TUI or one attached UI.

## Run

```sh
mise run web -- -- --model fake --no-session
```

`serve.py` starts `jig serve --stdio` with the arguments after `--` and prints a URL with a token. Open the URL. The server listens only on `127.0.0.1`. The proxy exits when no core that it started runs. Each core runs until the proxy exits and the last browser tab on it closes.

To attach to an already running core instead of starting a new one, or run a single proxy that connects to any session on the machine:

```sh
python3 examples/web/serve.py --port 0 --session <session-id>
python3 examples/web/serve.py --port 0 --socket /path/to/sock --background
python3 examples/web/serve.py --hub --port 7419 --token-file ~/.local/state/jig/web-token
```

- `--port PORT` sets the port (default `7419`, `0` picks a free port).
- `--jig PATH` sets the jig binary. The default is `$JIG`, then `zig-out/bin/jig`, then `jig` on `PATH`.
- `--socket PATH` attaches to an existing core Unix socket instead of spawning `jig serve --stdio`.
- `--session ID` attaches to the live core socket for session `ID`.
- `--hub` stays running across all sessions without starting an initial core.
- `--token-file PATH` reads or generates the auth token in a private (`0600`) file so the URL stays stable across restarts. `JIG_WEB_TOKEN` also supplies a token.
- `--background` binds the HTTP port, prints the URL, and forks the proxy into the background. In socket mode, the proxy exits automatically after the core stops.

To launch the web UI from a running Jig session's command palette, copy `examples/web/init.lua` into your configuration directory as `web.lua` and add `require("web")` to `init.lua`.

The sidebar lists the sessions in the current directory, or in all directories. Click a session to open it in the tab. A dot shows the state of each session with a live core: blue while an agent works, orange while it waits for you, red after a run fails and green when it is idle. The current activity shows under the name. If the session has a live core, the tab attaches to that core. If not, the proxy starts `jig serve --stdio --session ID` in the session's directory. Drag the sidebar's right edge to resize it, or double-click the edge to reset its width. The `+` button starts a new session in a new core. The open session's child agents show under it as a tree, which its arrow folds. Click an agent to see its transcript. Prompts, actions, Stop, the model, the thinking level and the title then go to that agent. The URL's fragment holds the session's ID, so a reload or a copied link opens the same session.

The command palette lists the core's actions and the page's commands, such as a new session, a model or a thinking level. Open it with Ctrl+K, Ctrl+Shift+P (Cmd on macOS) or the `>_` icon. Type to filter the list. Press Enter to run the selected command.

The settings menu (the gear icon) sets the theme, the reply font, light or dark, and how tool calls, thinking and timestamps show. The browser keeps the theme, the font and the light or dark choice.

The fake model has scripts for UI work: `ping`, `tools`, `sleep`, `slow`, `agent` and `$ COMMAND`. The `tools` script writes `fake.txt` in the working directory. The `agent` script starts a child agent that runs `slow`.

## How it connects

- The browser reads core messages from `/events` as server-sent events.
- The browser sends each request as a POST to `/rpc`.
- The browser reads saved and live sessions from `/sessions`.
- A POST to `/open` with a session ID, `"new"` or no session makes sure that a core runs the session and returns its ID. The browser then reads `/events?session=ID`.
- Each browser tab is a separate UI on its core's socket, so several tabs can be open at once on the same or different sessions.
- When the core restarts, each tab reconnects and attaches to the new core.
- In the prompt box, press `Enter` to send, `Shift+Enter` for a newline, and `Alt+Enter` to interrupt an active run and send immediately.
- On a touch screen, `Enter` adds a newline. Tap the send button to send.
- A prompt sent during a run waits in a queue and shows dimmed above the prompt box. `Send now` interrupts the run and sends it. The pencil button puts it back in the prompt box.
- `/events`, `/rpc`, `/open`, `/sessions`, `/status`, `/upload`, and `/reload` need the token. All requests need a `Host` of `127.0.0.1` or `localhost`. Without these checks, any web page could send prompts to the agent.
- Reload from Settings or the command palette restarts the active core and reloads `serve.py` in-place with the same port and token, then refreshes the page. Sending `SIGHUP` to `serve.py` also reloads the proxy in-place and refreshes connected tabs.
- Paste, drag-and-drop, or attach images from the composer. `/upload` saves each image to a private temporary directory and prepends its path to the prompt so the agent can inspect it with `read`.

## Vendored libraries

Markdown and syntax highlighting use local copies in `examples/web/vendor/` with no network requests at run time:

- `examples/web/vendor/highlight.min.js` (`highlight.js` 11.11.1, BSD-3-Clause in `highlight.js.LICENSE`)
- `examples/web/vendor/zig.min.js` (`highlightjs-zig` 1.0.2, MIT in `zig.LICENSE`)
- `examples/web/vendor/markdown-it.min.js` (`markdown-it` 14.1.0, MIT in `markdown-it.LICENSE`)

## Test

```sh
mise run test-web
```
