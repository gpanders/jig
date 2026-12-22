# Getting started

## Install

Build and install Jig from the repository root. Building Jig requires Zig 0.17.1 or later. The bundled web UI also needs Node.js. Add `-Dweb-ui=false` to build without it.

```sh
zig build -Doptimize=ReleaseSafe --prefix "$PREFIX"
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
jig --model workers-ai/deepseek-v4.1-flash
```

`jig auth login` prompts for a credential and for each value that the provider URL and headers use, such as the Cloudflare account ID. It saves them in a file readable only by the current user. Providers also read credentials from environment variables or commands. See [Configuration](configuration.md#providers) to configure other providers or set a default model in `init.lua`.

Jig has two UIs:

- `jig` starts a new session in the [terminal UI](tui.md).
- `jig web` serves the [web UI](web.md) on `127.0.0.1` and prints its address.

Both UIs can show the same session at the same time.

## Command-line options

| Command | Behavior |
| --- | --- |
| `jig` | Start a new session in the working directory. |
| `jig -c`, `jig --continue` | Resume the most recent non-empty session for the working directory. |
| `jig --no-session` | Run without saving the session to disk. |
| `jig --model <name>` | Select the starting model (`provider/name` or unambiguous `name`). For a new session, Jig exits and lists the known models when the name matches none, or more than one. |
| `jig --thinking <level>` | Set the starting thinking level: `off`, `low`, `medium`, `high`, or `max`. |
| `jig --no-init` | Start without loading `init.lua`. |
| `jig -h`, `jig --help` | Print the commands and options, then exit. An unknown option prints an error and exits with status 1. |
| `jig serve [options]` | Run only the core. UIs attach through its socket. Accepts `--session <id>` to resume a saved session. The core runs until a client sends `stop`. |
| `jig serve --stdio [options]` | Run only the core, with a client on standard input and output. The core ends once that client and every UI on its socket disconnected. |
| `jig --log-file <path>` | Write the core's standard error (including structured logs and panics) to `<path>`. Structured logs also append to `$XDG_STATE_HOME/jig/jig.log` (or `~/.local/state/jig/jig.log`, rotated at 10 MiB to `.1`). Set `JIG_LOG` to `off`, `err`, `warn`, `info`, or `debug` to override the log level (defaults to `info`). |
| `jig attach <session> [options]` | Attach the TUI to a running core with session ID `<session>`, or resume that saved session from disk in its original directory. |
| `jig attach fd://<n> [options]` | Attach the TUI to a core on socket file descriptor `<n>` (`>= 3`). When the core is a child of the TUI's process, the TUI reads its `pid` file after attaching so it can collect its exit status. Additional options apply if the TUI starts a replacement core. |
| `jig attach unix://<path> [options]` | Attach the TUI to the core that listens on the socket at the absolute path `<path>`. |
| `jig session <subcommand> [options]` | Inspect and control live cores over their Unix sockets without the TUI: `ls`, `start`, `status`, `inspect`, `send`, `tail`, `wait`, `events`, `interrupt`, `title`, `restart`, `stop`, and `rpc`. Targets accept an exact session ID, unique substring, `SESSION/N` for a child agent, or `unix://PATH`. Pass `--json` for structured JSON output (or NDJSON from `events`). Exit code `124` indicates a `--timeout` expiry. Run `jig session --help` for full usage. |
| `jig auth login <provider\|mcp:server>` | Store a provider API key and the values its URL and headers use, or run OAuth 2.1 login for an MCP server. |
| `jig auth logout <provider\|mcp:server>` | Remove stored credentials for a provider or MCP server. |
| `jig docs [topic...]` | Open the installed docs in a web browser, at the search results for `topic`. |
| `jig web [options] [-- CORE ARGS...]` | Serve the built-in browser UI over localhost (`127.0.0.1`). Connects to all live and saved sessions, or scopes to a single target with `--attach <session\|unix://PATH>`. |

## Sessions and restarts

Each Jig core runs one session. Jig stores sessions under `$XDG_STATE_HOME/jig/sessions` (default: `~/.local/state/jig/sessions`), in one directory for each project. The directory name is the project path with each run of other characters than letters, digits, `_`, `.` and `-` replaced by `-`. For example, `/home/me/src/app` becomes `-home-me-src-app`. When that name is too long or another project has it, a hash of the path ends the name. Only one core writes to a session file at a time. Jig syncs each record to disk before it writes the next, so a power loss or a system crash loses at most the record that was being written. When a core ends, Jig compresses the session's files with gzip. Jig decompresses them when the session resumes.

Changing directories with the `cd` tool moves the root agent inside its current core.

Each UI has a command to reload or restart Jig. When the `jig` executable on disk and process-level settings (`sandbox`, `mcp`, `providers`, `auth`) have not changed, Jig reloads `init.lua`, skills, prompts, agents, and UI options in place without restarting the core or interrupting running turns or background jobs. When the executable or a process-level setting changed, Jig replaces the active core from the binary on disk. If a turn, child agent, or background job is running, Jig latches the restart, pauses active root and child agents at their next turn boundaries, yields waiting background jobs at safe points once external jobs finish, restarts, and resumes paused agents from the journal. A background job that saved a step resumes from that step with the same job ID. This includes the jobs that wait for child agents. A session started with `--no-session` is lost on restart.

Each core listens on a socket in a private runtime directory keyed by its session id:

- On Linux: `$XDG_RUNTIME_DIR/jig/<session-id>/sock`, or `/tmp/jig-<uid>/<session-id>/sock` without `XDG_RUNTIME_DIR`.
- On macOS: `$TMPDIR/jig/<session-id>/sock` (or `$TMPDIR/jig-<uid>/<session-id>/sock` if `TMPDIR` resolves to `/tmp`).

The `pid` file next to the socket holds the core's process id. Multiple UIs can connect to the same core through the socket. Commands in the sandbox cannot reach the socket.

Clients interact with a core through `attach`, `subscribe`, and `replay`:

- `attach` registers an interactive UI. Its response holds the session snapshot. An attached UI can answer dialogs and run actions. Any client can restart or stop the core or stop a background job.
- `subscribe` streams an agent's live events (status, actions, and future transcript messages). A client can subscribe to several agents. Pass `stream: false` to receive finished `reply` messages instead of streaming deltas and tool output. A client with any subscription also receives the session's events, such as notices, dialogs, and agent changes, once each.
- `replay` sends an agent's past transcript framed by `replay_started` and `replay_ended`, plus any active run state when `before` is omitted. Passing `stream: false` replays finished `reply` messages without tool output. Passing `limit` replays the latest window and sets `cursor` in `replay_ended` when earlier history remains. Passing that cursor as `before` fetches the preceding page with `prepend: true` in `replay_started`.

A UI can pipeline `attach`, `subscribe`, and `replay` in that order. Send `subscribe` before `replay` so the client misses no live events between the snapshot and the subscription. A `replay_started` with `prepend: false` replaces any earlier transcript items. A watch-only client subscribes (and optionally replays) without attaching.

Core lifetime depends on how the core started:

- `jig serve --stdio` (used by the TUI) exits once every connected client disconnects.
- Standalone `jig serve` runs until a client sends `stop`.

When a core that ran a saved session stops and starts again, any unfinished tool call receives the result `result unknown: the core stopped` and does not run again.

## Queued prompts

Prompts submitted while a run is active wait in a queue. Jig sends queued prompts with the next tool results. If the reply has no tool calls, Jig sends the queued prompts next, in the same run.

A UI can send the queued prompts now with the `send_now` action, or return them to the editor with `recall` while the run continues. The `interrupt` action stops the run and also returns them to the editor. [Core actions](keys.md#core-actions) lists these actions.
