# 1. The big picture

jig is a coding agent harness written in Zig. It sends a conversation to a language model, runs the tools that the model calls, and repeats until the model has no more calls. This section names jig's main parts and the rules that hold them together.

## A core and its clients

A session runs in one process, the core. The core holds the conversation, calls the model, runs tools, and writes the session to disk. It has no screen. It sends what happens as messages over a [protocol](/docs/protocol), and it accepts requests over the same protocol.

A UI is a client of the core. The TUI and the web UI that ship with jig use the same protocol as any other client, with no special access. Several clients can attach to one core at the same time. Two people can watch one session, or one person can watch it in a terminal and a browser at once.

This split has three reasons:

- The core can run with no UI attached. A core started with `jig serve` runs until a client stops it or its session has been idle for a set time. UIs can attach to it and leave at any time.
- A new UI needs only the protocol. It does not need to change the core.
- The core cannot depend on one UI's needs, because every UI reaches it the same way.

The `jig` command starts a core, a UI, or both. Running `jig` in a terminal starts the TUI and a new core, connected by a socket pair. Every core also listens on a socket in a runtime directory named by the session id, so any client can find a live core from its id. [Getting started](/docs/getting-started) lists the commands.

## One session, one tree

A session is a tree of agents. The user prompts the root agent. Any agent can start child agents to work in parallel. Every agent in the tree runs the same code, and the root has no special rules. Section 4 explains the tree.

A core runs exactly one tree. A new session is a new core. The ids of the session and its agents never change, so a client or an extension can store them.

## Small, fast, and extensible

jig keeps its core small and its resource use low. The [benchmarks](/docs/benchmarks) track memory, CPU time, and executable size for each commit. Work that can happen at compile time does not happen at run time.

Behavior that is not essential to the core belongs in Lua. Extensions add tools, change requests before they go to the model, check tool calls, and add UI actions. The core runs one Lua VM. Hooks and render functions run with a time limit, so a slow extension cannot stall the core. Section 5 explains hooks and Lua.

## Module boundaries

The source tree is split into modules. Each module may import only the modules that the figure shows. The build checks these boundaries. The core and the TUI never import each other. Both depend on the protocol module, which defines every request and message.

<!-- figure module-map -->

## Design rules

These rules hold across the code. Later sections explain each one.

- **One owner for shared state.** One task, the Loop, changes agents, clients, dialogs, and tool calls. Other tasks send it events, or borrow one agent's conversation for one step and return it. Each piece of state has one writer at a time, so the conversation needs no lock (section 2).
- **State machines without I/O.** The agent and its runs are state machines that convert events into commands. The Loop and its workers carry out the commands. Tests and this guide's figures can run the state machines directly (section 2).
- **Every agent is the same.** The root and its children run the same code, and the model, Lua, and the user steer them through the same operations (section 4).
- **Nothing waits.** Long work runs as a background job, so an agent can continue while a build or a child agent runs (section 4).
- **The journal is the session.** Every change to a conversation is appended to a journal on disk. A core can stop, crash, or replace itself, and the session continues from the journal (section 7).

The core's main types are in [core.zig](core/core.zig), [Loop.zig](core/Loop.zig), and [Agent.zig](core/Agent.zig). The protocol is in [protocol.zig](protocol/protocol.zig).
