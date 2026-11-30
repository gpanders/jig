# Web UI

A reference UI for jig in a browser. It uses only the protocol, so it shows where the core assumes the TUI or one attached UI.

## Run

```sh
mise run web -- --model fake --no-session
```

`serve.py` starts `jig serve --stdio` with the arguments after `--` and prints a URL with a token. Open the URL. The server listens only on `127.0.0.1`.

- `--port PORT` sets the port (default `7419`, `0` picks a free port).
- `--jig PATH` sets the jig binary. The default is `$JIG`, then `zig-out/bin/jig`, then `jig` on `PATH`.

The fake model has scripts for UI work: `ping`, `tools`, `sleep`, `slow` and `$ COMMAND`. The `tools` script writes `fake.txt` in the working directory.

## How it connects

- The browser reads core messages from `/events` as server-sent events.
- The browser sends each request as a POST to `/rpc`.
- One browser connection is the UI at a time. A new connection replaces the old one, and the proxy detaches a UI whose connection closes.
- The proxy changes request IDs, so IDs from different page loads do not collide in the core.
- `/events` and `/rpc` need the token. All requests need a `Host` of `127.0.0.1` or `localhost`. Without these checks, any web page could send prompts to the agent.

## Test

```sh
mise run test-web
```
