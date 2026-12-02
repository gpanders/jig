# Web UI

A reference UI for jig in a browser. It uses only the protocol, so it shows where the core assumes the TUI or one attached UI.

## Run

```sh
mise run web -- -- --model fake --no-session
```

`serve.py` starts `jig serve --stdio` with the arguments after `--` and prints a URL with a token. Open the URL. The server listens only on `127.0.0.1`. The core runs until the proxy exits and the last browser tab closes.

To attach to an already running core instead of starting a new one:

```sh
python3 examples/web/serve.py --port 0 --session <session-id>
python3 examples/web/serve.py --port 0 --socket /path/to/sock --background
```

- `--port PORT` sets the port (default `7419`, `0` picks a free port).
- `--jig PATH` sets the jig binary. The default is `$JIG`, then `zig-out/bin/jig`, then `jig` on `PATH`.
- `--socket PATH` attaches to an existing core Unix socket instead of spawning `jig serve --stdio`.
- `--session ID` attaches to the live core socket for session `ID`.
- `--background` binds the HTTP port, prints the URL, and forks the proxy into the background. In socket mode, the proxy exits automatically after the core stops.

To launch the web UI from a running Jig session's command palette, copy `examples/web/init.lua` into your configuration directory as `web.lua` and add `require("web")` to `init.lua`.

The settings menu (the gear icon) sets the theme, the reply font, light or dark, and how tool calls, thinking and timestamps show. The browser keeps the theme, the font and the light or dark choice.

The fake model has scripts for UI work: `ping`, `tools`, `sleep`, `slow` and `$ COMMAND`. The `tools` script writes `fake.txt` in the working directory.

## How it connects

- The browser reads core messages from `/events` as server-sent events.
- The browser sends each request as a POST to `/rpc`.
- The browser reads saved and live sessions from `/sessions`.
- Each browser tab is a separate UI on the core's socket, so several tabs can be open at once.
- When the core restarts, each tab reconnects and attaches to the new core.
- In the prompt box, press `Enter` to send, `Shift+Enter` for a newline, and `Alt+Enter` to interrupt an active run and send immediately.
- `/events`, `/rpc`, and `/sessions` need the token. All requests need a `Host` of `127.0.0.1` or `localhost`. Without these checks, any web page could send prompts to the agent.

## Vendored libraries

Markdown and syntax highlighting use local copies in `examples/web/vendor/` with no network requests at run time:

- `examples/web/vendor/highlight.min.js` (`highlight.js` 11.11.1, BSD-3-Clause in `highlight.js.LICENSE`)
- `examples/web/vendor/zig.min.js` (`highlightjs-zig` 1.0.2, MIT in `zig.LICENSE`)
- `examples/web/vendor/markdown-it.min.js` (`markdown-it` 14.1.0, MIT in `markdown-it.LICENSE`)

## Test

```sh
mise run test-web
```
