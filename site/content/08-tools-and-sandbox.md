# 8. Tools and sandbox

A tool call is where the model acts on the world. It reads and writes files, runs commands, and starts other agents. This section explains how jig passes each tool only what it needs, how calls run in parallel and in the background, and how the sandbox limits what they can reach.

## A tool declares what it needs

A tool's `execute` function lists the capabilities it takes as parameters. jig passes only those. There are four:

| Capability | Provides | Available |
| --- | --- | --- |
| `Env` | Files, the environment, the sandbox limits, and static configuration. | Always. |
| `Call` | The call's id, its abort signal, and channels for output and progress. | Always. |
| `Runtime` | Live core services: agents, jobs, Lua, and other tools. | While the core runs. |
| `Turn` | Things that belong to the agent's current turn: its working directory, its activity line, and the call's interactive actions. | Only in the foreground. |

jig checks the parameter list at compile time. A tool that takes `Turn` must not allow background calls, and the build fails otherwise. A background call outlives its turn, so it must not change the agent's directory or activity after that turn has ended.

A tool cannot reach the core except through `Runtime`. When the core stops, every `Runtime` operation fails cleanly, so a late call cannot use freed state.

## Calls in a batch

A reply can contain several tool calls. jig runs consecutive read-only calls at the same time, and also consecutive calls to the same tool when it allows concurrency. Other calls run one at a time, in order. A tool that offers the user interactive actions while it runs, such as a stop action, always runs alone.

## Background calls

Any tool can declare a `background` parameter. A call with `background` set to true runs as a job: the call returns at once with a job id, and the work continues. Its completion arrives later as an event (section 4).

One rule decides whether a call runs in the background, whoever makes it: the model, a `lua` script, or an extension. A call runs as a job when its `background` argument is true, or when it leaves the argument out and the tool's default is true. `agent__spawn` and `agent__message` default to true and hide the parameter from the model, so a model's spawn never blocks its turn.

## Calls in steps

A call can run as a series of steps. Each step returns either a result or the saved state of its next step, as JSON. A job stores the state of its current step.

Steps make background work survive a restart (section 7). A job in the middle of a step does not block the restart. The new core starts the job again with the same id and runs the next step from the saved state. The wait for a child agent is such a step, so a restart does not end it. A tool without steps has no saved state, so a restart waits for it to finish or stops it.

## Visibility

A tool can be available to the model directly, through Lua, or both. An extension can also hide a tool until discovery. The `lua` tool lists the signatures available to scripts, including tools with Lua-only visibility.

Group related tools with `jig.tool.namespace`. A script calls `jig.tools.documents.search(args)`. An extension calls `ctx.tools.documents.search.execute(args)`.

For a large namespace, set `collapse = true` to show only its name and tool count. Scripts can look up individual signatures with `jig.catalog.describe("documents.search")`. MCP servers use this compact form by default.

## The sandbox

The sandbox is off until the user configures `jig.sandbox`. When it is on, reads are allowed by default and writes are denied outside the allowed paths. jig's credential file is always denied.

The enforcement differs by platform:

- On macOS, the kernel sandbox enforces the rules for file tools and for every command that `bash` runs, including network rules.
- On Linux, jig checks file access in its own file tools and filters the environment that `bash` passes to commands.

Per-command rules use shims. A shim is a copy of the `jig` executable placed first on `PATH` under a command's name, such as `git`. When the command runs, the shim asks the core whether it may run and with which limits. It then runs the real command or exits with the reason for the denial. A rule can also ask the user, which opens a dialog.

The sandbox limits belong to the directory's place (section 3). A command keeps the limits of the place where it started, even if the agent moves.

The capabilities are in [tools.zig](tools/tools.zig). Jobs are in [job.zig](tools/job.zig). The sandbox is in [sandbox.zig](sandbox/sandbox.zig). [Sandbox](/docs/sandbox) documents the rules and their syntax.
