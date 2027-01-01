# 5. Hooks and Lua

jig's core does only what every user needs. Everything else is an extension written in Lua: custom tools, checks on tool calls, changes to the request, UI actions, and timers. This section explains where extensions can act, and how the core stays fast and safe while they run.

## Hooks run at fixed points

A hook is a Lua function that runs at a fixed lifecycle point. The agent and turn points follow the turn from section 2:

| Point | A hook can |
| --- | --- |
| `session_start` | Prepare a session before its first turn, and again after a reload. |
| `agent_spawn` | Observe a new agent before its first turn. |
| `turn_start` | Observe the start of a turn. |
| `step_start` | Change the system prompt sections, the tools, and the messages that go into one request. |
| `tool_call` | Block a call, or ask the user about it first. |
| `tool_yield` | Edit a running tool's partial results and progress. |
| `tool_result` | Change a result before the model receives it. |
| `step_end` | Observe a finished step. |
| `before_turn_end` | Continue the turn with a new prompt. |
| `turn_end` | Observe the end of a turn. |
| `agent_quiescent` | Observe that an agent has no turn, no running jobs, and no waiting input. The agent does not wait for this hook. |

Other hooks run when a UI attaches and when an agent changes directory. Extensions can also define and emit their own events. [Tools and hooks](/docs/tools-and-hooks#hooks) documents each hook.

Hooks for one point run in the order they were registered. Each hook receives the changes that earlier hooks made. A later extension can therefore build on an earlier one, and the order in `init.lua` decides the result.

Hooks run for every agent, with a context that identifies the agent. One extension can treat the root and its children the same way, or check which agent it runs for.

## A failed check blocks

An extension that checks tool calls must not let a call through because of a bug. A `tool_call` hook that fails blocks the call. A failed `tool_yield` hook withholds the update and stops the tool. A failed `tool_result` hook withholds the result. A failure in any other hook changes nothing, and the turn continues. Every failure is reported to the user as a notice.

## One VM, many requests

The core runs one Lua VM. A single task owns it, as the Loop owns the agents. Other tasks send it requests: run a hook, call a tool, render a call for a UI.

Each request runs as a Lua coroutine. When Lua code waits, for example for a command or for another agent, its coroutine yields and the VM runs other requests. A tool that waits a minute for a build does not stop a hook in another agent.

Each kind of request has a time limit, because each kind blocks something different:

| Kind | Limit | Blocks |
| --- | --- | --- |
| Render | 50 ms | A UI that draws a tool call. |
| Rule, such as a model catalog parser | 500 ms | Loading models. |
| Hook | 10 s | The agent's run (except `agent_quiescent`, `ui_attach`, and `change_directory`). |
| Task, such as a tool call | None | Nothing. The user can stop it. |

Lua code cannot hide an interrupt. jig replaces `pcall`, `xpcall`, and `coroutine.resume` with versions that pass an interrupt or a timeout through, so an extension that catches every error still stops when it must.

## Extensions use the same operations

An extension steers agents through the same operations as the model and the user: spawn, post, wait, interrupt, and stop (section 4). There is no separate API with its own rules.

A callback's context decides what it may do. A context tied to an agent acts with that agent's permissions. It can interrupt or stop only the agent and its descendants. A context without an agent, such as a UI action or global timer, has user-level permissions and can wait on, interrupt, or stop any agent (entries posted through `ctx.post` still carry `origin = "extension"`).

The `lua` tool runs model-written Lua in a fresh VM with no access to the extension's VM. It can call other tools and open dialogs, but it cannot register hooks or reach the user's configuration.

The Lua host is in [extension.zig](lua/extension.zig) and [LuaActor.zig](lua/LuaActor.zig). The wrapped error functions are in [lua.zig](lua/lua.zig). Registered tools and hooks are in [registry.zig](tools/registry.zig).
