# 7. Hooks and Lua

`init.lua` registers hooks with `jig.on(event, fn)`. Hooks for one event run in registration order. Each hook receives the changes made by earlier hooks.

| Event | Effect |
| --- | --- |
| `turn_start` | Modifies the prompt sections, tools, and tail events for one turn's request. |
| `turn_end` | Read-only. Runs when a turn ends, after the reply and its tool calls. |
| `tool_call` | May return a rejection reason to block the call, or a dialog. |
| `tool_result` | Modifies the result text or error flag. |
| `run_start` | Read-only. |
| `before_run_end` | May return a prompt to continue the run. |
| `run_end` | Read-only. |
| `ui_attach` | Modifies the UI's options. |
| `change_directory` | Read-only. Receives the old and new directories after an agent changes directory. |

Extensions register MIME-to-MIME converters during init with `jig.converter { from, to, execute }`. Matching converters run in registration order until one returns converted bytes or a file path.

Run hooks fire for every agent's run, with `ctx` identifying the agent. `run_start` honors that agent's abort latch. `turn_end` and `run_end` ignore the latch and run within the 10 s hook budget. A run continued from a previous run skips `run_start`.

A failing `tool_call` hook blocks the call. A failing `tool_result` hook withholds the result. Errors in other hooks leave state unchanged.

Extensions register custom events with `jig.on("namespace.name", fn)` and emit them with `jig.emit` or `ctx.emit`. The `jig` namespace is reserved. Handlers run in registration order, may yield, and may mutate the event payload in place. `examples/hooks/project.lua` uses this mechanism to resolve a project root on `project.resolve` (checking jj before git).

## Lua host

`lua/extension.zig` hosts one Lua VM, owned by a single task in `lua/LuaActor.zig`. Callers enqueue requests into its inbox. Each request executes as a coroutine and yields while waiting on background work so other requests continue running on the VM.

| Request kind | Time budget |
| --- | --- |
| Render | 50 ms |
| Rule (such as a catalog parser) | 500 ms |
| Hook | 10 s |
| Task | None |

`lua/lua.zig` wraps `pcall`, `xpcall`, and `coroutine.resume` so Lua code cannot swallow an interrupt. `lua/library.zig` provides jig's Lua standard library, including `jig.time`, `jig.models`, and core introspection. `lua/store.zig` backs `jig.store`, a session-scoped key-value store. `tools/registry.zig` stores registered tools and hooks. `lua/jig.lua` provides type definitions for the full API.

## The ctx object

A callback's `ctx` holds its runtime context. Its fields are `now`, `cwd`, `session`, `title`, `model`, `thinking`, and `agent` (a read-only view of the calling agent). Its methods:

- `set("title" | "activity" | "model" | "thinking", value)` updates the context's agent.
- `history`, `usage`, and `compact` read the agent's conversation and trigger compaction.
- `spawn{ title, prompt, agent? }` creates a child agent, sends its initial prompt, and returns `{ number, agent, job }`.
- `send{ to?, text | event, interrupt? }` delivers a prompt or event (defaulting to the context's own agent when `to` is omitted).
- `wait(n)` yields until agent `n` becomes quiescent and returns its result.
- `interrupt{ agent?, reason? }` ends a run. `stop{ agent? }` stops an agent and all of its jobs.
- `jobs` lists the agent's background jobs.
- `after(seconds, fn)` schedules `fn` to run later for this agent.
- `emit` fires an extension event.
- `fs` and `exec` run relative to `ctx.cwd`, while globals `jig.fs` and `jig.exec` run relative to the core's directory.

A context without an agent acts as the user: its sends originate from the user and may target any agent. A context tied to an agent may act only on itself and its descendants.

## Actions, dialogs, and timers

- `jig.action{ name, label, execute, ui? }` registers an action that UIs list and invoke. `ui` restricts it to named UIs.
- `jig.ui.action("tui.open_editor", args)` asks UIs to run one of their own actions via `run_action`. Each UI returns one result, and `call:results()` iterates them in the order they arrive. `jig.ui.list()` returns the attached UIs.
- `jig.ui.dialog{ items, activity?, execute? }` opens a dialog. Every dialog is a list of choices, any of which may accept typed input. `activity` is what the asking agent shows while it waits.
- `jig.after` and `jig.every` schedule callbacks not tied to any agent.
- `jig.exec` runs an argv list directly without a shell. On timeout it sends SIGTERM to the process group, followed by SIGKILL 2 s later.
- `jig.models.text` performs a one-shot model call.

**Why it is this way**

- One Lua VM owned by a single task avoids cross-thread Lua locking while coroutines keep blocking work non-blocking.
- Caller-scoped APIs live on `ctx` while session-wide APIs live on globals.
- A single `ctx.set` replaces separate setter functions.
- Lua delivers all input through `ctx.send`, while `ctx.interrupt` only ends a run.
- `ctx.spawn` accepts a prompt and returns the same fields as `agent/spawn`.
- Blocking calls like `ctx.wait` raise an error outside yieldable callbacks.
- One unified dialog format avoids compatibility wrappers.
- UI action names use dot notation (`<ui>.<action>`).
