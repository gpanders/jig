# 1. The big picture

jig is a coding agent harness written in Zig. It is small, fast, resource efficient (see [Benchmarks](/docs/benchmarks)), and extensible. The heart of jig is the core, which implements the main agent loop and communicates to clients and UIs over an RPC [protocol](/docs/protocol).

The core is configurable and extensible with Lua. Any UI can implement the protocol and speak with a jig core. Jig can communicate with multiple UIs at once, enabling multi-user workflows or multiple views for a single user. Jig itself ships with two (optional) bundled UIs: a TUI and a web UI.

## Processes and roles

The `jig` binary plays separate roles depending on how it is invoked:

| Command | Role |
| --- | --- |
| `jig` | Runs the TUI and forks a new core with `jig serve --stdio`, connected over a socket pair. |
| `jig serve [--stdio]` | Runs a core. With `--stdio`, it serves its parent client on standard input and output. Every core also serves clients on the `sock` file in its runtime directory. |
| `jig attach fd://N`, `unix://PATH`, or a session id | Runs the TUI and connects to an existing core without starting a new one. |
| `jig web` | Runs an HTTP proxy that serves the bundled web UI and bridges each browser connection to a core. |
| `jig session` | Headless client that inspects and controls live cores. |
| `jig auth` | Manages provider and MCP credentials. |
| `jig docs` | Searches the bundled documentation. |
| A shim name | Runs as a shim for a sandboxed command. |

Each core has a runtime directory named by its session id: `$XDG_RUNTIME_DIR/jig/<session id>`, else `/tmp/jig-<uid>/<session id>`, or `$TMPDIR/jig/<session id>` on macOS. This directory contains `pid` and `sock`. Any client can locate a live core from the session id alone.

A core's lifetime depends on how it was started. A core started with a client (the TUI socket pair or stdio) exits when its last connection closes. Quitting the TUI stops any cores it started. It never stops a core that another UI is still attached to.

## Module Map

The directory layout enforces module boundaries by strictly defining what modules may import other modules. This is enforced with lint rules. This ensures, for example, that the core does not depend on any code from the TUI (but the TUI _may_ depend on code in the core).

<!-- figure module-map -->

## Design rules

- Single ownership concurrency model. Only the Loop task modifies agents, clients, dialogs, and calls. Other tasks post events to it.
- `Agent` and `Run` perform no I/O. They convert events into commands. The Loop and its workers execute those commands (see [State machine](/docs/machine)).
- The core's state is made durable through an append-only journal. This allows cores to be stopped, resumed, and restarted without losing any state (see [Section 9](/docs/journal-sessions-on-disk-and-restart)).
- Every agent in the agent tree operates under the same rules and behaviors. The root agent has no special cases or rules. Some actions may only be done to descendant agents; for example, while any agent can message any other agent in the tree, only ancestor agents can interrupt or stop another agent. Likewise, messages sent to sibling or "cousin" agents are fire and forget, while a message sent to a descendant agent tracks that agent's run as a background job.
