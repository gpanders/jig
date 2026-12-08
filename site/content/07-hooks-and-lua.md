# 7. Hooks and Lua

`init.lua` registers hooks with `jig.on(event, fn)`. Hooks for one event run in registration order, and each receives the changes made by earlier hooks.

| Event | Effect |
| --- | --- |
| `turn_start` | Modifies the prompt sections, tools, and tail events for one turn's request. |
| `turn_end` | Read-only. Runs when a turn ends, after the reply and its tool calls. |
| `tool_call` | It can return a reason to block the call, or a dialog. |
| `tool_result` | The text of the result, or whether it is an error. |
| `run_start` | Nothing. |
| `before_run_end` | It can return a prompt to continue the run. |
| `run_end` | Nothing. |
| `ui_attach` | The options of the UI. |
| `change_directory` | Nothing. It gets the old and the new directory after an agent moves. |
| `project` | No longer built in. The example project hook handles the `project.resolve` extension event, described below. |

Run hooks fire for every agent's run, and `ctx` names the agent. `run_start` stops on that agent's latch. `turn_end` and `run_end` take no latch and run within the 10 s hook budget. A run that continues the run before it skips `run_start`.

A failing `tool_call` hook blocks the call. A failing `tool_result` hook withholds the result. Errors in the other hooks change nothing.

An extension adds its own events with `jig.on("namespace.name", fn)` and fires them with `jig.emit` or `ctx.emit`. The `jig` namespace is reserved. Handlers run in order, may yield and change the event in place. `examples/hooks/project.lua` uses this: it resolves a project root on `project.resolve`, jj first and then git.

## Lua host

`lua/extension.zig` hosts one Lua VM, and `lua/LuaActor.zig` owns it from a single task. Callers submit requests to its inbox. Each request runs as a coroutine and yields while it waits on background work, so other requests keep running on the VM.

| Kind of request | Time budget |
| --- | --- |
| Render | 50 ms |
| Rule, such as a catalog parser | 500 ms |
| Hook | 10 s |
| Task | None |

`lua/lua.zig` wraps `pcall`, `xpcall` and `coroutine.resume`, so Lua code cannot catch an interrupt. `lua/library.zig` is jig's standard library for Lua, with `jig.time`, `jig.models` and introspection of the core. `lua/store.zig` backs `jig.store`, a small key-value store kept with the session. `tools/registry.zig` holds the tools and hooks. `lua/jig.lua` is the typed reference for the whole API.

## The ctx object

A callback's `ctx` holds its runtime context. Its fields are `now`, `cwd`, `session`, `title`, `model`, `thinking` and `agent`, a read-only view of the calling agent. Its methods:

- `set("title" | "activity" | "model" | "thinking", value)` changes the agent of this context.
- `history`, `usage` and `compact` read the agent's conversation and compact it.
- `spawn{ title, prompt, agent? }` adds a child and sends it the prompt. It returns `{ number, agent, job }`.
- `send{ to?, text | event, interrupt? }` delivers a prompt or an event. Without `to` it goes to the context's own agent.
- `wait(n)` yields until agent `n` is quiescent and returns its result.
- `interrupt{ agent?, reason? }` ends a run. `stop{ agent? }` stops an agent and its jobs.
- `jobs` lists the agent's background jobs.
- `after(seconds, fn)` runs `fn` later for this agent.
- `emit` fires an extension event.
- `fs` and `exec` start at `ctx.cwd`. The globals `jig.fs` and `jig.exec` start at the core's directory.

A context with no agent acts as the user: its sends come from the user, and it may act on any agent. A context with an agent may act on itself and the agents below it.

## Actions, dialogs and timers

- `jig.action{ name, label, execute, ui? }` registers an action that UIs list and run. `ui` limits it to named UIs.
- `jig.ui.action("tui.open_editor", args)` asks a UI to run one of its own actions. The core sends `run_action` to that UI.
- `jig.ui.dialog(questions, fn)` opens a dialog. Every dialog is a list of options, and any option can take typed input.
- `jig.after` and `jig.every` schedule callbacks that belong to no agent.
- `jig.exec` runs an argv list, never through a shell. On a timeout it sends SIGTERM to the process group, then SIGKILL 2 s later.
- `jig.models.text` makes a one-shot model call.

**Why it is this way**

- One Lua VM, owned by one task. Lua code that waits yields.
- APIs that depend on the caller go on `ctx`. The globals do not.
- One `ctx.set` replaces the separate setters.
- Lua delivers all input through `ctx.send`, and `ctx.interrupt` only ends a run.
- `ctx.spawn` takes a prompt and returns the same details as `agent/spawn`.
- Blocking calls such as `ctx.wait` raise outside a callback that can yield.
- One dialog kind, with no compatibility wrappers.
- UI action names use a dot: `<ui>.<action>`.
