# 9. Tools and sandbox

jig includes the following built-in tools (with agent and job tools implemented in `tools/agent.zig` and `tools/job.zig`):

| Tool | Purpose |
| --- | --- |
| `read` | Read a text file or an image. |
| `write` | Create or replace a file atomically. |
| `edit` | Apply exact text replacements atomically. |
| `bash` | Run a command with `bash -c` while streaming output. |
| `cd` | Change the calling agent's working directory. |
| `display` | Show a file or inline visual (image, SVG, HTML, Markdown, or text) inline or on a named `surface` without sending it back to the model. |
| `skill` | Load a skill's instructions by name from the active skill directories. |
| `lua` | Execute Lua in a fresh sandboxed VM with access to other tools (`jig.tools`, `jig.parallel`). |
| `agent/spawn`, `agent/message`, `agent/interrupt` | Start and steer child agents (section 5). |
| `job/status`, `job/output`, `job/wait`, `job/stop` | Inspect, wait on, or stop background jobs. |

`write` and `edit` preserve symlinks and permissions. They reject special files and files with multiple hard links. jig tracks every file touched by `read`, `write`, and `edit`. If a tracked file changes on disk externally, the next tool result or event reports the modification.

`together()` groups consecutive tool calls in a reply that can run concurrently: consecutive read-only calls or consecutive calls to tools that opt into concurrency, capped at 16 per batch. Tools declaring interactive actions always execute alone. A tool's `visibility` field determines how the model can invoke it: `both`, `direct`, `lua`, or `deferred`.

## Tool capabilities

Tool execution separates capabilities into four types on `tools.Context`:

- `Env`: OS handles and static call configuration (`io`, `gpa`, `environ`, `metadata`, `sandbox`, `skills`, `spill`, `lua`, and `depth`). `Env` holds no live `Core` pointers.
- `Call`: Per-invocation execution channel (`abort`, `stopped`, `call_id`, `call_summary`, `detail`, `hidden`, `seen`, `output`, `progress`, `nested`, `restart`, `background`, and `job`).
- `Runtime`: Agent-scoped, reference-counted handle to live core services (`display`, `notify`, Lua model and introspection operations, `Store`, agent spawning and messaging, `Jobs`, and the `Tools` registry). `Core` backs `Runtime` with `RuntimeGate` using `RefCounted`. `Jobs` access acquires a scoped `JobsLease` through the gate so in-flight calls drain before `Core.deinit()`. After `Core.stop()`, calls return an unavailable error or no-op.
- `Turn`: Foreground-turn-exclusive capabilities (`cd`, `activity`, `actions`, and `detach`). Background snapshots set `turn` to `null`. Detaching a foreground tool revokes `Turn` before the turn exits.

`Builtin(module)` inspects `module.definition.execute` at compile time and projects only its declared parameter types (`Context`, `Env`, `Call`, `Runtime`, `?Runtime`, `Turn`, `?Turn`, `?*Seen`, `Detail`, `Allocator`, and `Args`). A tool declaring non-optional `Runtime` or `Turn` returns an error result when that capability is absent. `Builtin` rejects at compile time any tool that requires `Turn` without setting `.background = false`.

A tool with `background` set takes a boolean `background` argument. A call runs as a job when the argument is true, or when the call leaves it out and the schema's `background` property sets `default` to true. The same rule holds for the model, `lua` scripts, and extensions. A property whose `visibility` is `"lua"` is left out of the schema sent to the model. Lua stubs show the full schema. The agent tools declare their `background` property this way with `default` set to true, so a model's call always runs as a job and a Lua call can wait for the result. An MCP tool whose schema declares its own `background` property keeps that meaning and never runs as a job.

## Continue steps

A tool call runs as a series of steps. `execute` is the first step. A step returns a `Result`. When the result sets `next`, the call has not finished: `next` holds the JSON state of the next step, and `Tool.continue` runs that step from the state. The call ends when a step returns a result without `next`. A continue step never receives `Turn`.

A job records the state of its current continue step. At a restart, a job in a continue step does not block the restart. The `restart` record lists the job with its tool, call id, and state. The new core starts the job again with the same id and runs the continue step from the saved state. If the tool is no longer available, the resumed job fails. A tool without `continue` runs all its work in `execute`, so a restart waits for it or stops it.

A Lua tool declares its continue step as the `continue` field of `jig.tool`. Its steps return `ctx.continue(state)` in place of a result. jig encodes the state as JSON when the step returns, and the call fails when the state does not encode. The new core finds `continue` by the tool's name after it loads `init.lua` again.

## Sandbox

The sandbox is disabled unless `jig.sandbox` is configured. Reads are permitted by default while writes are denied outside `/dev/null`. Access to jig's credential file is always denied. On macOS, the kernel sandbox enforces rules for `read`, `write`, `edit`, `display` (when reading a `path`), `skill`, and `bash`, including network and per-command rules. On Linux, jig checks file access for `read`, `write`, `edit`, `display` (when reading a `path`), and `skill`, and filters the environment passed to `bash`.

Shims are copies of the jig binary placed first on `PATH`, one per command listed in `jig.sandbox.commands`. A shim queries the core over its socket (`sandbox_run`), then either executes the real binary under its profile or exits with the denial reason. An `"ask"` rule opens an approval dialog. Each `Place` owns its own sandbox limits. A `bash` call retains the limits of the place where it started.
