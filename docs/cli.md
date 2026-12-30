# Command line

This page lists the `jig` commands and their options. It also explains how to message another session and how to control a session from a script.

## Commands and options

| Command | Behavior |
| --- | --- |
| `jig` | Start a new session in the working directory. |
| `jig -c`, `jig --continue` | Resume the most recent non-empty session for the working directory. |
| `jig --no-session` | Run without saving the session to disk. |
| `jig --model <name>` | Select the starting model (`provider/name` or unambiguous `name`). For a new session, Jig exits and lists the known models when the name matches none, or more than one. |
| `jig --thinking <level>` | Set the starting thinking level: `off`, `low`, `medium`, `high`, or `max`. |
| `jig --no-init` | Start without loading `init.lua`. |
| `jig -h`, `jig --help` | Print the commands and options, then exit. An unknown option prints an error and exits with status 1. |
| `jig serve [options]` | Run only the core. UIs attach through its socket. Accepts `--session <id>` to resume a saved session. The core runs until a client sends `stop` or the session reaches its [idle limit](configuration.md#session-limits). |
| `jig serve --lua <file>`, `jig serve -l <file>` | Run the Lua `<file>` after `init.lua`. See [Configure one session](configuration.md#configure-one-session). |
| `jig serve --stdio [options]` | Run only the core, with a client on standard input and output. The core ends once that client and every UI on its socket disconnected. The [idle limit](configuration.md#session-limits) also applies. |
| `jig --log-dir <dir>` | Write each session's log to `<dir>/<session-id>.log`. The log holds the core's standard error, including structured logs and panics. A resumed session adds to its log. Errors that stop a core during startup go to standard error instead. Without this option, the TUI keeps the logs of its sessions in a temporary directory and deletes them when it exits. Structured logs also append to `$XDG_STATE_HOME/jig/jig.log` (or `~/.local/state/jig/jig.log`, rotated at 10 MiB to `.1`). Set `JIG_LOG` to `off`, `err`, `warn`, `info`, or `debug` to override the log level (defaults to `info`). |
| `jig attach <session> [options]` | Attach the TUI to a running core with session ID `<session>`, or resume that saved session from disk in its original directory. |
| `jig attach fd://<n> [options]` | Attach the TUI to a core on socket file descriptor `<n>` (`>= 3`). When the core is a child of the TUI's process, the TUI reads its `pid` file after attaching so it can collect its exit status. Additional options apply if the TUI starts a replacement core. |
| `jig attach unix://<path> [options]` | Attach the TUI to the core that listens on the socket at the absolute path `<path>`. |
| `jig session <subcommand> [options]` | Inspect and control live cores over their Unix sockets without the TUI: `ls`, `start`, `status`, `inspect`, `send`, `tail`, `wait`, `events`, `interrupt`, `title`, `restart`, `stop`, and `rpc`. Targets accept an exact session ID, unique substring, `SESSION/N` for a child agent, or `unix://PATH`. Pass `--json` for structured JSON output (or NDJSON from `events`). Exit code `124` indicates a `--timeout` expiry. See [Message another session](#message-another-session) and [Control sessions from a script](#control-sessions-from-a-script). |
| `jig auth login <provider\|mcp:server>` | Store a provider API key and the values its URL and headers use, or run OAuth 2.1 login for an MCP server. |
| `jig auth logout <provider\|mcp:server>` | Remove stored credentials for a provider or MCP server. |
| `jig docs [topic...]` | Open the installed docs in a web browser, at the search results for `topic`. |
| `jig web [options] [-- CORE ARGS...]` | Serve the built-in browser UI over localhost (`127.0.0.1`). Connects to all live and saved sessions, or scopes to a single target with `--attach <session\|unix://PATH>`. |

## Message another session

An agent can use `jig session` to send a message to an agent in another session. To message an agent in the same session, use the [`agent__message`](configuration.md#child-agents) tool instead.

1. Find the session. `ls` prints the ID, state, title, and working directory of each running session. Add `--all` to include saved sessions.

   ```sh
   jig session ls
   ```

2. Send the message as a post. Include your session ID, because the recipient does not receive it automatically. Jig sets `JIG_SESSION_ID` in the environment of the `bash` tool.

   ```sh
   jig session send "$id" --name session.message \
     "From session $JIG_SESSION_ID: is the parser change ready? Reply with: jig session send $JIG_SESSION_ID --name session.message TEXT"
   ```

3. If you need the reply before you continue, add `--wait` and a `--timeout` shorter than the `bash` tool's timeout. The command prints the recipient's last reply.

   ```sh
   jig session send "$id" --name session.message --wait --timeout 100 \
     "From session $JIG_SESSION_ID: is the parser change ready?"
   ```

With `--name`, the recipient's model receives the text in `<message name="session.message">` tags. Without `--name`, the text arrives as a prompt from the user.

An idle recipient starts a turn. A running recipient reads the message before its next request. Use `--interrupt` to end its current step so that it reads the message at once, or `--no-run` to leave the message for its next turn.

`send` works only with a running session. To message a saved session, first resume it with `jig session start --session ID`.

If the wait times out, the recipient keeps the message. Do not send it again. Run `jig session wait "$id"` to continue waiting, then `jig session tail "$id"` to read the reply.

## Control sessions from a script

`jig session` starts, prompts, inspects, and stops cores without a UI. Use it in scripts and to test a configuration, a tool, or a hook. To write a client that stays connected, see [Protocol](protocol.md).

### Example

This script starts a core, sends a prompt, prints the reply and the output of each tool, and stops the core:

```sh
id=$(jig session start --cwd "$PWD" --json | python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])')
jig session send "$id" "Run the tests" --wait --timeout 300
jig session tail "$id" --tools
jig session stop "$id"
```

`jig session start` returns when the core accepts connections. If the core cannot start, the command prints the core's error and exits with status 1. Pass `--lua <file>` to [configure the session](configuration.md#configure-one-session).

`TARGET` is a session ID, a unique part of one, `SESSION/N` for child agent `N`, or `unix://PATH`. Subcommands that accept `--agent` take a full agent ID, `/N`, or `N` (`0` or `/0` for the root). Run `jig session <subcommand> --help` for all options.

### Exit status

| Status | Meaning |
| --- | --- |
| `0` | The command succeeded. This includes a turn that failed: read `reason` and `error`. |
| `1` | The command or its request failed. Standard error has the reason. |
| `2` | The arguments are not valid. |
| `124` | The `--timeout` expired. |

### JSON output

With `--json`, a command prints one line of JSON. An empty string means that there is no value, unless the value can be `null`.

| Command | Fields |
| --- | --- |
| `ls` | An array of objects with `id`, `cwd`, `title`, `preview`, `state`, `activity`, `jobs`, `live`, `locked`, and `socket`. `live` is true for a running core. `locked` is true for a saved session that another process has open. `socket` is `null` for a saved session. |
| `start` | `id`, `cwd`, `title`, `preview`, `state`, `activity`, `jobs`, `socket`, and `pid`. |
| `status` | The fields of `start` without `pid`. |
| `inspect` | `socket`, `session`, `details`, `usage`, `agents`, `jobs`, and `dialogs`. `session` has `id`, `cwd`, `model`, and `level`. `--full` adds the model list and job results. |
| `send` | `id`, `agent`, `submitted`, and `bytes`. `--wait` adds `reason`, `reply`, `error`, `running_agents`, `running_jobs`, and `open_dialogs`. |
| `tail` | `session`, `agent`, and `turns`. See [Turns](#turns). |
| `wait` | `target`, `reason`, `reply`, `error`, `running_agents`, `running_jobs`, and `open_dialogs`. |
| `interrupt` | `agent` and `interrupted`. |
| `title` | `agent` and `title`. |
| `restart` | `id`, `outcome`, and `reason`. `outcome` is `restarting`, `pending`, `cancelled`, or `reloaded`. `reason` explains a `pending` restart. |
| `stop` | `id` and `stopped`. |

These fields have the same meaning in each command:

- `id` is the session ID.
- `state` is `idle`, `running`, `waiting` (a dialog is open), or `failed`. `ls` also uses `saved`.
- `activity` is the current activity, the open dialog's activity, or the error of a failed run.
- `jobs` is the number of running background jobs. In `inspect`, it is the list of jobs.
- `reply` is the agent's last reply during the wait.
- `error` is the error of the agent's last turn, or `null`.

`events` and `rpc` do not have `--json`, because they always print protocol messages. `protocol-reference.md` in the installed documentation describes these messages and the objects in `inspect`.

#### Turns

Each item of `turns` has these fields:

| Field | Value |
| --- | --- |
| `role` | `user`, `assistant`, or `post`. |
| `text` | The text of the prompt, reply, or post. |
| `name`, `origin`, `from` | For a post: its name, the kind of sender, and the ID of the agent that sent it. |
| `time` | Unix time in milliseconds. |
| `tools` | The reply's tool calls. Empty without `--tools`. |

Each item of `tools` has `id`, `name`, `summary`, `result_summary`, `output`, and `is_error`. `summary` is the one-line label of the call. `output` is the text that the tool returned.

A turn that calls tools has several `assistant` turns: one for each reply. `tail` prints the last 4 turns by default. Use `--turns` to change that.

### Wait for a condition

`wait --until COND` and `send --wait --until COND` block until the condition is true. `reason` is the condition that ended the wait.

| Condition | True when |
| --- | --- |
| `quiescent` | The agent and every agent below it are quiescent: they are idle and have no background jobs. Default for `wait`. |
| `idle` | The agent is idle. Its child agents and jobs can still run. |
| `dialog` | A dialog belonging to the agent or an agent below it is open. Unowned dialogs (from actions, timers, or `agent_quiescent`) do not match. |
| `failed` | The agent's last turn failed. |
| `any` | A dialog belonging to the agent or an agent below it is open, the agent's last turn failed, or the agent and every agent below it are quiescent. Default for `send --wait`. |

`send --wait` ignores the state from before the prompt. `wait` returns at once if the condition is already true. Set `--timeout` in a script, because both commands wait without a limit by default.
