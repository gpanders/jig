# 1. The big picture

jig is a coding agent harness written in Zig 0.17. Lua 5.5 runs configuration and extensions. The terminal UI uses vaxis. The web UI is a Svelte app served by jig.

## Processes and roles

The core and the UIs run as separate processes. They communicate over one JSON-lines protocol. A single binary plays every role. `main.zig` parses the command, then `src/app/` executes it.

| Command | Role |
| --- | --- |
| `jig` | Runs the TUI. With `--session <id>`, it looks for a live core holding that session and attaches to its socket. Otherwise it starts `jig serve --stdio` as a child process and communicates over a socket pair. |
| `jig serve [--stdio]` | Runs a core. With `--stdio`, it serves its parent client on standard input and output. Every core also serves clients on the `sock` file in its runtime directory. |
| `jig attach fd://N`, `unix://PATH`, or a session id | Runs a TUI on an existing connection or core. A restarted TUI starts this way. |
| `jig web` | Runs an HTTP proxy that serves the bundled web UI and bridges each browser connection to a core. |
| `jig session` | Inspects and controls live cores over their Unix sockets (`app/client.zig` and `app/session_cmd.zig`) without the TUI. |
| `jig auth` | Manages provider and MCP credentials. |
| `jig docs` | Searches the bundled documentation. |
| A shim name | Runs as a shim for a sandboxed command. |

Each core has a runtime directory named by its session id: `$XDG_RUNTIME_DIR/jig/<session id>`, else `/tmp/jig-<uid>/<session id>`, or `$TMPDIR/jig/<session id>` on macOS. This directory contains `pid` and `sock`. Any client can locate a live core from the session id alone.

A core's lifetime depends on how it was started. A core started with a client (the TUI socket pair or stdio) exits when its last connection closes. Quitting the TUI stops any cores it started. It never stops a core that another UI is still attached to.

## Layers

| Module | Contents | May import |
| --- | --- | --- |
| `base` | cli, Latch, logging, paths, tracing, tripwire | nothing |
| `protocol` | `protocol/wire.zig`, `protocol/protocol.zig`, content, dialogs, status, actions, options | `base` |
| `net` | `net/http.zig`, `net/tls.zig`, `net/sse.zig`, `net/oauth.zig` | `base` |
| `runtime` | runtime directories, the socket, peer credentials check | `base`, `protocol` |
| `providers` | `providers/provider.zig`, the four API shapes, `providers/models.zig`, `providers/catalog.zig`, `providers/auth.zig`, `providers/chain.zig`, the fake provider | `base`, `protocol`, `net`, `runtime` |
| `sandbox` | `sandbox/sandbox.zig`, `sandbox/shims.zig`, `sandbox/denials.zig` | `base`, `protocol`, `runtime` |
| `session` | `session/Journal.zig`, `session/Store.zig`, `session/dirs.zig`, `session/list.zig` | `base`, `protocol`, `runtime`, `providers/provider.zig` |
| `prompt` | `prompt/prompt.zig`, `prompt.md`, context, skills, agent definitions, docs, `prompt/FileCache.zig` | `base`, `protocol`, `runtime`, `providers/models.zig` |
| `tools` | `tools/registry.zig`, built-in tools, `tools/job.zig`, `tools/agent.zig`, `tools/mcp.zig`, `tools/lua.zig` | every module above, except `net` |
| `core` | `core/core.zig`, `core/Loop.zig`, `core/Agent.zig`, `core/Run.zig`, `core/Session.zig`, `core/Place.zig`, `core/Outbox.zig`, `core/connection.zig`, `core/replay.zig`, `core/compaction.zig`, `core/Vars.zig` | every module above, except `net` |
| `lua` | `lua/extension.zig`, `lua/LuaActor.zig`, `lua/lua.zig`, `lua/library.zig`, `lua/store.zig`, `jig.lua` | every module above, except `net` |
| `app` | `serve`, `attach`, `child`, `remote`, `commands`, `flags` | everything |
| `tui`, `web` | the two UIs | `base`, `protocol`, `runtime`, `session/list.zig`, `session/dirs.zig` |
| `wasm` | The WebAssembly modules of the site: the `Agent` state machine (`wasm/agent.zig`), the connection outbox (`wasm/outbox.zig`) and the session journal on a simulated disk (`wasm/journal.zig`) | `core`, `protocol`, `session` |

A few files import beyond the table: the provider implementations import `tools/tools.zig`, `prompt/prompt.zig` imports `providers/provider.zig` and `tools/tools.zig`, `tools/mcp.zig` imports `net`, and `tools/lua.zig` imports parts of `lua`.

<!-- figure module-map -->

## Design rules

- Single owner. Only the Loop task modifies agents, clients, dialogs, and calls. Other tasks post events to it.
- `Agent` and `Run` perform no I/O. They convert events into commands. The Loop and its workers execute those commands.
- The journal is append-only while its core runs. Every conversation change appends a record. When the core exits, jig trims and compresses the journal (section 9).
- Each agent has its own abort latch. An interrupt stops one agent. A stop halts the agent and all work it owns.
- Every agent exposes its own status, activity, model selection, usage, and dialogs on the wire. The root agent is only the agent with no parent.
- One core manages one agent tree. Each agent maintains its own working directory, updated by `cd`.
- A module may import only the targets allowed by the layer table.

**Why it is this way**

- One binary and one core-UI protocol keep the core UI-agnostic. Maintaining the web UI alongside the TUI validates that boundary.
- The Loop decides and workers perform I/O (functional core, imperative shell). State owned by the Loop needs no locks. The few values that other tasks read, such as the place list and usage, have their own mutexes.
- One agent tree and one session run per core. A UI switches sessions by detaching from one core and attaching to another.
- A core's lifetime follows how it was started, without a separate exit flag.
- All agents share the same implementation. Only their position in the tree differs.
