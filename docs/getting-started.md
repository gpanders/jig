# Getting started

## Install

Build and install Jig from the repository root. Building Jig requires Zig 0.17.1 or later. The bundled web UI also needs Node.js. Add `-Dweb-ui=false` to build without it.

```sh
zig build -Doptimize=safe --prefix "$PREFIX"
```

For example, set `PREFIX="$HOME/.local"` for a user-local install. This installs:

- The `jig` binary in `$PREFIX/bin`
- Documentation in `$PREFIX/share/jig/doc`
- Example configurations and extensions in `$PREFIX/share/jig/doc/examples`
- Lua type declarations in `$PREFIX/share/jig/types`

Add `$PREFIX/bin` to `PATH`, or run `$PREFIX/bin/jig`.

## Start a session

Configure a credential for a provider, then start Jig. The built-in `anthropic`, `openai`, and `google` providers read `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, and `GEMINI_API_KEY`, so exporting one is enough:

```sh
export ANTHROPIC_API_KEY=...
jig
```

Or store a credential with `jig auth login`. For example, to use the built-in `workers-ai` provider:

```sh
jig auth login workers-ai
jig --model workers-ai/deepseek-v4.1-flash-1214
```

`jig auth login` prompts for a credential and for each value that the provider URL and headers use, such as the Cloudflare account ID. It saves them in a file readable only by the current user. Providers also read credentials from environment variables or commands. See [Configuration](configuration.md#providers) to configure other providers or set a default model in `init.lua`.

Jig has two UIs:

- `jig` starts a new session in the [terminal UI](tui.md).
- `jig web` serves the [web UI](web.md) on `127.0.0.1` and prints its address.

Both UIs can show the same session at the same time.

See [Command line](cli.md) for all commands and options.

## Sessions and restarts

Each Jig core runs one session. Jig stores sessions under `$XDG_STATE_HOME/jig/sessions` (default: `~/.local/state/jig/sessions`), in one directory for each working directory. The directory name is the working directory's path with each run of other characters than letters, digits, `_`, `.` and `-` replaced by `-`. For example, `/home/me/src/app` becomes `-home-me-src-app`. When that name is too long or another working directory has it, a hash of the path ends the name. Only one core writes to a session file at a time. Jig syncs each record to disk before it writes the next, so a power loss or a system crash loses at most the record that was being written. When a core ends, Jig compresses the session's files with gzip. Jig decompresses them when the session resumes.

Changing directories with the `cd` tool moves the root agent inside its current core.

Each UI has a command to reload or restart Jig. When the `jig` executable on disk and process-level settings (`sandbox`, `mcp`, `providers`, `auth`) have not changed, Jig reloads `init.lua`, skills, prompts, agents, and UI options in place and refreshes configured MCP tool catalogs in the background without restarting the core or interrupting running turns or background jobs. When the executable or a process-level setting changed, Jig replaces the active core from the binary on disk. If a turn, child agent, or background job is running, Jig latches the restart, pauses active root and child agents at their next step boundaries, yields waiting background jobs at safe points once external jobs finish, restarts, and resumes paused agents from the journal. A background job that saved a checkpoint resumes from that checkpoint with the same job ID. This includes the jobs that wait for child agents. A session started with `--no-session` is lost on restart.

Each core listens on a socket in a private runtime directory keyed by its session id:

- On Linux: `$XDG_RUNTIME_DIR/jig/<session-id>/sock`, or `/tmp/jig-<uid>/<session-id>/sock` without `XDG_RUNTIME_DIR`.
- On macOS: `$TMPDIR/jig/<session-id>/sock` (or `$TMPDIR/jig-<uid>/<session-id>/sock` if `TMPDIR` resolves to `/tmp`).

The `pid` file next to the socket holds the core's process id. A core removes its directory when it exits. After a crash, the directory stays until the session starts again. Multiple UIs can connect to the same core through the socket. Commands in the sandbox cannot reach the socket.

Clients interact with a core through `attach`, `subscribe`, `replay`, and `search`:

- `attach` registers an interactive UI. Its response holds the session snapshot. An attached UI can answer dialogs and run actions. Any client can restart or stop the core or stop a background job.
- `subscribe` streams an agent's live events (status, actions, and future transcript messages). A client can subscribe to several agents, or omit `agent` to subscribe to all of them. Pass `events` to receive only the listed messages, such as `["notice", "dialog_opened"]`. Pass `stream: false` to receive finished `reply` messages instead of streaming deltas and tool output. A client also receives the session's events that a subscription selects, such as notices, dialogs, and agent changes, once each.
- `replay` sends an agent's past transcript framed by `replay_started` and `replay_ended`, plus any active turn state when the page reaches the end of the transcript. Each finished reply is one `reply` message. Passing `stream: false` leaves out the reply in progress and tool output. Passing `limit` replays the latest entries. `replay_ended` reports the first and last ID of the page in `from` and `to`. Passing `from` or `to` limits the replay to the entries from or up to a given ID, inclusive.
- `search` finds entries in the transcripts of one agent or of every agent in the session. See [Search the transcripts](protocol.md#search-the-transcripts).

A UI can pipeline `attach`, `subscribe`, and `replay` in that order. Send `subscribe` before `replay` so the client misses no live events between the snapshot and the subscription. A replayed page replaces the entries that the client has for the same IDs. A watch-only client subscribes (and optionally replays) without attaching.

Core lifetime depends on how the core started:

- `jig serve --stdio` (used by the TUI and `jig web`) exits once the client on its standard input and every UI disconnected, even if watch-only clients are connected.
- Standalone `jig serve` runs until a client sends `stop` or its session reaches the idle limit.

The [idle limit](configuration.md#session-limits) applies to every core. It is 4 hours for saved sessions and off with `--no-session`.

When a core that ran a saved session stops and starts again, any unfinished tool call receives the result `result unknown: the core stopped` and does not run again.

## Queued prompts

Prompts submitted while a turn is active wait in a queue. Jig sends queued prompts with the next tool results. If the reply has no tool calls, Jig sends the queued prompts next, in the same turn.

A UI can send the queued prompts now with the `send_now` action, or return them to the editor with `recall` while the turn continues. The `interrupt` action stops the turn and also returns them to the editor. [Core actions](keys.md#core-actions) lists these actions.
