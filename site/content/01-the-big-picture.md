# 1. The big picture

jig is a coding agent harness. It is written in Zig 0.17. Lua 5.5 runs the configuration and the extensions. The terminal UI uses vaxis. The web UI is Svelte, and jig serves it itself.

## Processes and roles

The core and the UIs are separate processes. They speak one JSON-lines protocol. One binary plays every role. `main.zig` reads the command, and the files in `src/app/` run it.

| Command | Role |
| --- | --- |
| `jig` | Runs the TUI. With `--session <id>`, it first looks for a live core that holds that session and attaches to its socket. Otherwise it starts `jig serve --stdio` as a child and talks to it over a socket pair. |
| `jig serve [--stdio]` | Runs a core. With `--stdio`, it serves the client that started it on standard input and output. Every core also serves clients on the `sock` file in its runtime directory. |
| `jig attach fd://N`, `unix://PATH` or a session id | Runs a TUI on an existing connection or core. A restarted TUI starts this way. |
| `jig web` | Runs an HTTP proxy that serves the bundled web UI and bridges each browser connection to a core. |
| `jig auth` | Manages provider and MCP credentials. |
| `jig docs` | Searches the bundled documentation. |
| A shim's name | Runs as a shim for a sandboxed command. |

Each core has a runtime directory named by its session id: `$XDG_RUNTIME_DIR/jig/<session id>`, else `/tmp/jig-<uid>/<session id>`, or `$TMPDIR/jig/<session id>` on macOS. It holds `pid` and `sock`. Any client finds a live core from the session id alone.

A core's lifetime matches how it started. A core that got a client at startup (the TUI's socket pair, or stdio) ends when its last connection closes. Quitting the TUI stops the cores it started. It never stops a core that another UI still has attached.

## Layers

| Module | What it holds | May import |
| --- | --- | --- |
| `base` | Latch, logging, paths, tracing, tripwire | nothing |
| `protocol` | `protocol/wire.zig`, `protocol/protocol.zig`, content, dialogs, status, actions, options | `base` |
| `net` | `net/http.zig`, `net/tls.zig`, `net/sse.zig`, `net/oauth.zig` | `base` |
| `runtime` | runtime directories, the socket and its peer check | `base`, `protocol` |
| `providers` | `providers/provider.zig`, the four API shapes, `providers/models.zig`, `providers/catalog.zig`, `providers/auth.zig`, `providers/chain.zig`, the fake provider | `base`, `protocol`, `net`, `runtime` |
| `sandbox` | `sandbox/sandbox.zig`, `sandbox/shims.zig`, `sandbox/denials.zig` | `base`, `protocol`, `runtime` |
| `session` | `session/Journal.zig`, `session/Store.zig`, `session/dirs.zig`, `session/list.zig` | `base`, `protocol`, `runtime`, `providers/provider.zig` |
| `prompt` | `prompt/prompt.zig`, `prompt.md`, context, skills, agent definitions, docs, `prompt/FileCache.zig` | `base`, `protocol`, `runtime`, `providers/models.zig` |
| `tools` | `tools/registry.zig`, the built-in tools, `tools/job.zig`, `tools/agent.zig`, `tools/mcp.zig`, `tools/lua.zig` | every module above, except `net` |
| `core` | `core/core.zig`, `core/Loop.zig`, `core/Agent.zig`, `core/Run.zig`, `core/Session.zig`, `core/Place.zig`, `core/Outbox.zig`, `core/connection.zig`, `core/replay.zig`, `core/compaction.zig`, `core/Vars.zig` | every module above, except `net` |
| `lua` | `lua/extension.zig`, `lua/LuaActor.zig`, `lua/lua.zig`, `lua/library.zig`, `lua/store.zig`, `jig.lua` | every module above, except `net` |
| `app` | `serve`, `attach`, `child`, `remote`, `commands`, `flags` | everything |
| `tui`, `web` | the two UIs | `base`, `protocol`, `runtime`, `session/list.zig`, `session/dirs.zig` |

The `lint/` tool checks these rules on every build, tests included. A few file edges are allowed beyond the table: the provider shapes import `tools/tools.zig`, `prompt/prompt.zig` imports `providers/provider.zig` and `tools/tools.zig`, `tools/mcp.zig` imports `net`, and `tools/lua.zig` imports parts of `lua`.

<!-- module-map -->

## Design rules

- One owner. Only the Loop task changes the state of agents, clients, dialogs and calls. Other tasks post events to it.
- Agent and Run do no I/O. They turn events into commands. The Loop and its workers carry out the commands.
- The journal only grows while its core runs. A change to the conversation appends a record. When the core ends, jig trims and compresses it (section 9).
- Each agent has its own abort latch. An interrupt reaches one agent. A stop reaches the agent and the work that it owns.
- Every agent has its own status, activity, selection, usage and dialogs on the wire. The root is only the agent with no parent.
- One core holds one agent tree. Each agent has its own working directory, which a cd changes.
- A module imports only the modules that the layer table allows. `lint` checks it.
- Source files hold no comments, except the doc comments of the protocol and comments that Greg approved.

**Why it is this way**

- One binary and a protocol between core and UI keep the core UI-agnostic. A second reference UI, the web UI, checks that boundary.
- The Loop decides and workers do the I/O: functional core, imperative shell. One owner and compile-time checks keep the state safe without locks.
- One agent tree per core, and one session per core. A UI switches sessions by leaving one core and attaching to another.
- A core's lifetime comes from how it started. There is no exit flag.
- Every agent is the same. Only its place in the tree differs.
- The source tree is split into modules with checked import rules, and the rules cover tests too.
- No source comments. Greg approves the exceptions, and CI checks the approved list.
