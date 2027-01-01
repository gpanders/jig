# 8. Tools and sandbox

A tool call is where the model acts on the world. It reads and writes files, runs commands, and starts other agents. This section explains how jig passes each tool only what it needs, how calls run in parallel and in the background, and how the sandbox limits what they can reach.

## A tool declares what it needs

A tool's `execute` function lists the capabilities it takes as parameters. jig passes only those. There are four:

| Capability | Provides | Available |
| --- | --- | --- |
| `Env` | Files, the environment, the sandbox limits, and static configuration. | Always. |
| `Call` | The call's id, its abort signal, and channels for output and progress. | Always. |
| `Runtime` | Live core services: agents, jobs, Lua, and other tools. | While the core runs. |
| `Turn` | The agent's working directory, activity line, and signal to move the call to the background. | Only in the foreground. |

jig checks the parameter list at compile time. A tool that takes `Turn` must not allow background calls, and the build fails otherwise. A background call outlives its turn, so it must not change the agent's directory or activity after that turn has ended.

A tool cannot reach the core except through `Runtime`. When the core stops, every `Runtime` operation fails cleanly, so a late call cannot use freed state.

## Calls in a batch

A reply can contain several tool calls. jig runs up to 16 calls at the same time and records their results in the order of the calls. The system prompt asks the model to put only independent calls in one reply.

## Background calls

Any tool can declare a `background` parameter. A call with `background` set to true runs as a job: the call returns at once with a job id, and the work continues. Its completion arrives later as a post (section 4).

The same rule applies to calls from the model and from a `lua` script. With `background` set to true, the job starts before the first stage. With false, the caller waits for the final result. Without the argument, the call runs inline until a stage returns both a result and the state of its next stage. The caller receives that result and the job id. The job runs the remaining stages. `agent__spawn` returns the new agent's id this way, so a model's spawn never blocks its turn. A call through `ctx.tools.<name>.execute` always waits. Extensions can forward one stage at a time with `ctx.tools.<name>.advance(args, state)`.

## Calls in stages

A call can run as a series of stages. Each stage returns a result, the saved state of its next stage as JSON, or both. A job stores the original arguments and the saved state of its current checkpoint. Only the outer tool owns that checkpoint.

Steps make background work survive a restart (section 7). A job with a saved checkpoint does not block the restart. The new core starts the job again with the same id and runs the next stage from the saved state. The wait for a child agent is such a stage, so a restart does not end it. A tool without checkpoints has no saved state, so a restart waits for it to finish or stops it.

## Visibility

A tool can be available to the model directly, through Lua, or both. An extension can also hide a tool until discovery. The `lua` tool lists the signatures available to scripts, including tools with Lua-only visibility.

Register related tools with dotted names such as `documents.search`. Set optional shared defaults in `jig.tool.namespaces.documents`. A script calls `jig.tools.documents.search(args)`. An extension can call the same entry from an agent-owned `ctx.async.start` task, a tool, a tool hook, an action handler or an attachment provider’s `complete` and `resolve` callbacks.

For a large namespace, set `collapse = true` to show only its name and tool count. Scripts can look up individual signatures with `jig.catalog.describe("documents.search")`. MCP servers use this compact form by default.

Look up an MCP tool inside the callback after the server connects. Each lookup returns a fresh description bound to the current implementation. A saved entry fails if a refresh replaces the MCP tool. Calls return the structured value or text and `nil` on success, or `nil` and an error string on failure.

Extensions can call registered tools outside the agent’s list. Calls run inline without tool hooks or transcript entries. The agent’s sandbox still applies. The model and its scripts retain the agent’s restrictions and hooks.

## The sandbox

The sandbox is off until the user configures `jig.sandbox`. When it is on, reads are allowed by default and writes are denied outside the allowed paths. jig's credential file is always denied.

The enforcement differs by platform:

- On macOS, the kernel sandbox enforces the rules for file tools and for every command that `bash` runs, including network rules.
- On Linux, jig checks file access in its own file tools and filters the environment that `bash` passes to commands.

Per-command rules use shims. A shim is a copy of the `jig` executable placed first on `PATH` under a command's name, such as `git`. When the command runs, the shim asks the core whether it may run and with which limits. It then runs the real command or exits with the reason for the denial. A rule can also ask the user, which opens a dialog.

The sandbox limits belong to the directory's place (section 3). A command keeps the limits of the place where it started, even if the agent moves.

The capabilities are in [tools.zig](tools/tools.zig). Jobs are in [job.zig](tools/job.zig). The sandbox is in [sandbox.zig](sandbox/sandbox.zig). [Sandbox](/docs/sandbox) documents the rules and their syntax.
