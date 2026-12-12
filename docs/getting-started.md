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

Configure a credential for a provider, then start Jig. For example, to use the built-in `workers-ai` provider:

```sh
jig auth login workers-ai
jig --model workers-ai/deepseek-v4.1-flash
```

`jig auth login` prompts for a credential and for each value that the provider URL and headers use, such as the Cloudflare account ID. It saves them in a file readable only by the current user. Providers also read credentials from environment variables or commands. See [Configuration](configuration.md#providers) to configure other providers or set a default model in `init.lua`.

## Command-line options

| Command | Behavior |
| --- | --- |
| `jig` | Start a new session in the working directory. |
| `jig -c`, `jig --continue` | Resume the most recent non-empty session for the working directory. |
| `jig --no-session` | Run without saving the session to disk. |
| `jig --model <name>` | Select the starting model (`provider/name` or unambiguous `name`). |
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

Each Jig core runs one session. Jig stores sessions under `$XDG_STATE_HOME/jig/sessions` (default: `~/.local/state/jig/sessions`), in one directory for each project. The directory name is the project path with each run of other characters than letters, digits, `_`, `.` and `-` replaced by `-`. For example, `/home/me/src/app` becomes `-home-me-src-app`. When that name is too long or another project has it, a hash of the path ends the name. Only one core writes to a session file at a time. Jig syncs each record to disk before it writes the next, so a power loss or a system crash loses at most the record that was being written. When a core ends, Jig compresses the session's files with gzip. Jig decompresses them when the session resumes. When the TUI closes a saved session, Jig prints the `jig attach <id>` command to resume it.

Inside the TUI, open the command palette (`ctrl+shift+p`) to start a new session or switch to another session without leaving Jig. Switching happens in the TUI by opening or attaching to another core process, so an active run never stops when you switch away. When you switch back to one of the last eight sessions, the TUI shows its tabs and panes again. The TUI keeps connections to opened cores alive until you quit.

The session picker lists saved sessions and live cores with their state (`running`, `idle`, or `waiting on a dialog`). A saved session locked by an older core without a socket is marked `held by an older core`. The picker defaults to the current working directory. Press `alt+a` inside the picker to toggle between the current directory and all directories.

Changing directories with the `cd` tool moves the root agent inside its current core.

Press `ctrl+shift+r` at any time to reload or restart Jig. When the `jig` executable on disk and process-level settings (`sandbox`, `mcp`, `providers`, `auth`) have not changed, Jig reloads `init.lua`, skills, prompts, agents, and UI options in place without restarting the core or interrupting running turns or background jobs. When the executable or a process-level setting changed, Jig replaces both the active core and the TUI from the binary on disk. If a turn, child agent, or background job is running, Jig latches the restart, pauses active root and child agents at their next turn boundaries, yields waiting background jobs at safe points once external jobs finish, restarts, and resumes paused agents from the journal. A background job that saved a step resumes from that step with the same job ID. This includes the jobs that wait for child agents. Press `esc` while a restart is pending to cancel it and run any queued prompts, or press `ctrl+shift+r` a second time to interrupt live work (`interrupted by restart`) and restart immediately. Background sessions keep running untouched across the TUI restart. A session started with `--no-session` is lost on process restart, along with any unsent text in the editor.

Each core listens on a socket in a private runtime directory keyed by its session id:

- On Linux: `$XDG_RUNTIME_DIR/jig/<session-id>/sock`, or `/tmp/jig-<uid>/<session-id>/sock` without `XDG_RUNTIME_DIR`.
- On macOS: `$TMPDIR/jig/<session-id>/sock` (or `$TMPDIR/jig-<uid>/<session-id>/sock` if `TMPDIR` resolves to `/tmp`).

The `pid` file next to the socket holds the core's process id. Multiple UIs can connect to the same core through the socket. Commands in the sandbox cannot reach the socket.

Clients interact with a core through `attach`, `subscribe`, and `replay`:

- `attach` registers an interactive UI. Its response holds the session snapshot. An attached UI can answer dialogs and run actions. Any client can restart or stop the core or stop a background job.
- `subscribe` streams an agent's live events (status, actions, and future transcript messages). A client can subscribe to several agents. Pass `stream: false` to receive finished `reply` messages instead of streaming deltas and tool output. A client with any subscription also receives the session's events, such as notices, dialogs, and agent changes, once each.
- `replay` sends an agent's past transcript framed by `replay_start` and `replay_end`, plus any active run state when `before` is omitted. Passing `stream: false` replays finished `reply` messages without tool output. Passing `limit` replays the latest window and sets `cursor` in `replay_end` when earlier history remains. Passing that cursor as `before` fetches the preceding page with `prepend: true` in `replay_start`.

A UI can pipeline `attach`, `subscribe`, and `replay` in that order. Send `subscribe` before `replay` so the client misses no live events between the snapshot and the subscription. A `replay_start` with `prepend: false` replaces any earlier transcript items. A watch-only client subscribes (and optionally replays) without attaching.

Core lifetime depends on how the core started:

- `jig serve --stdio` (used by the TUI) exits once every connected client disconnects.
- Standalone `jig serve` runs until a client sends `stop`.

Quitting the TUI closes its core connections without sending `stop`. Any core with another connected client stays running. Any core started with `--stdio` and no remaining clients exits. Its session file stays on disk, so `jig attach <id>` resumes it later.

If the core stops unexpectedly during a saved session, the terminal UI starts a new core and resumes from the session file. Any unfinished tool call receives the result `result unknown: the core stopped` and does not run again. If the core stops twice in quick succession, or stops under `--no-session`, Jig exits.

## Default keys

| Key | Action |
| --- | --- |
| `enter` | Send the prompt (queues if a run is active). |
| `alt+enter` | Interrupt the active turn and send the prompt now (or send queued prompts if the editor is empty). |
| `shift+enter`, `ctrl+j` | Insert a new line. |
| `esc` | Stop the active run or any running extension action. |
| `alt+up` | Return your queued prompts to the editor without stopping the run. |
| `ctrl+c` | Stop the run, or clear the editor if idle, or quit if the editor is empty. |
| `ctrl+shift+p` | Open the command palette. |
| `ctrl+l` | Open the model picker. |
| `ctrl+p` | Switch to the next model. |
| `ctrl+t` | Switch to the next thinking level. |
| `ctrl+o` | Cycle the tools display: one row for the calls between two replies, one row for each call, or every call open. |
| `shift+tab` | Cycle thinking blocks: hidden, one label each, or in full. |
| `alt+b` | Move a running call to the background. When several calls offer this, pick one. |
| `alt+x` | Stop a running call. When several calls offer this, pick one. |
| `ctrl+shift+r` | Restart Jig and reload `init.lua`. |
| `ctrl+z` | Suspend Jig and return to the shell. Run `fg` to resume it. |
| `ctrl+s>t` | Enter `transcript` mode (navigate, expand, and copy transcript items). |
| `ctrl+s>b` | Enter `jobs` mode (inspect and stop background jobs). |
| `ctrl+s>v`, `ctrl+s>s` | Split the focused pane to the right or below. |
| `ctrl+s>a` | Switch the focused pane to another agent. |
| `ctrl+s>h`, `ctrl+s>j`, `ctrl+s>k`, `ctrl+s>l`, `ctrl+s>w` | Move focus to the pane on the left, below, above, on the right, or next. |
| `ctrl+s>q`, `ctrl+s>o` | Close the focused pane, or every other pane. |
| `ctrl+s>z` | Zoom the focused pane to fill the screen, or show every pane again. |
| `ctrl+s>c` | Open a new tab on the focused pane's agent. |
| `ctrl+s>n`, `ctrl+s>p`, `ctrl+s>1` to `ctrl+s>9` | Switch to the next tab, previous tab, or numbered tab. |
| `ctrl+s>x` | Close the current tab. |
| `pageup`, `pagedown` | Scroll the transcript. |
| `ctrl+y` | Quote the selected transcript text in the prompt. |

See [Keys and actions](keys.md) to change bindings or add custom actions.

## Queued prompts

Prompts submitted while a run is active wait in a queue. Jig sends queued prompts with the next tool results. If the reply has no tool calls, Jig sends the queued prompts next, in the same run.

Press `alt+enter` with a prompt in the editor to interrupt the current turn and send it immediately without an interrupted notice. With prompts already queued, press `alt+enter` (with an empty editor) to send them now, press `alt+up` to move them back into the editor while the run continues, or press `esc` to stop the run and return them to the editor.

## Transcript interactions

- Click the first row of a tool call or thinking block to expand or collapse it. The pointer changes to a hand over that row.
- The tool calls between two replies show as one row that counts each tool and the failed calls. A running call shows its own row below it. Click the group's row to show one row for each call. The `tools` [TUI option](tui.md#options) and `ctrl+o` change how calls show.
- An expanded tool call renders in a box showing at most 20 rows (configurable via the `open_call_rows` TUI option). Short call headers, such as a `bash` command, stay pinned in a top section while only the result scrolls. When the body exceeds the limit, a scrollbar marks the visible slice inside the right border. Use the mouse wheel over the box to scroll the body; scrolling up at the top or down at the end scrolls the transcript instead. Click `↕` on the call's header row to toggle between the row limit and the full body.
- An expanded running call shows its output as it comes, such as the output of `bash`. The body follows the end of the output until you scroll it up. Scroll it down to the end to follow the end again.
- An expanded `read` shows the lines read with line numbers. An expanded `write` shows the written content with line numbers. An expanded `edit` shows changes as hunks with three lines of context, like `git diff`.
- Hold `ctrl` or `alt` and click anywhere on a tool call or thinking block to expand or collapse it. Keep holding and drag to set every block the drag moves over to the same state.
- Drag across the transcript to select text and copy it on release. Copied text omits gutter marks and joins wrapped lines. Scroll with the mouse wheel while dragging to select across screens. The selection stays after the copy, so `ctrl+y` can quote it in the prompt, even after it scrolls off screen. While a selection exists, new output does not scroll the transcript. `esc` clears the selection before it interrupts a run.
- Rendered Markdown, such as a reply, copies as Markdown source. If the selection covers an entire element (bold text, a link, a list item, or a code block), the copy includes its markup. Tool output copies as displayed.
- Double-click to copy a word. Triple-click to copy a paragraph, code block, or table cell.

## Terminal status

In terminals that support the [program status protocol](https://www.superlogical.com/rex/docs/build/program-status) (OSC 7501), Jig reports its state:

- Working, with the current activity and progress when known
- Blocked, when a dialog waits for input during a run
- Error, when an error notice occurs during a run
- Done, when a run finishes while the terminal is unfocused
