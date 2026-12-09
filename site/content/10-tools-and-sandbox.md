# 10. Tools and sandbox

jig includes the following built-in tools (with agent and job tools implemented in `tools/agent.zig` and `tools/job.zig`):

| Tool | Purpose |
| --- | --- |
| `read` | Read a text file or an image. |
| `write` | Create or replace a file atomically. |
| `edit` | Apply exact text replacements atomically. |
| `bash` | Run a command with `bash -c` while streaming output. |
| `cd` | Change the calling agent's working directory. |
| `display` | Show a file or inline visual (image, SVG, HTML, Markdown, or text) to the user in the transcript without sending it back to the model. |
| `skill` | Load a skill's instructions by name from the active skill directories. |
| `lua` | Execute Lua in a fresh sandboxed VM with access to other tools (`jig.tools`, `jig.parallel`). |
| `agent/spawn`, `agent/message`, `agent/interrupt` | Start and steer child agents (section 5). |
| `job/status`, `job/output`, `job/wait`, `job/stop` | Inspect, wait on, or stop background jobs. |

`write` and `edit` preserve symlinks and permissions. They reject special files and files with multiple hard links. jig tracks every file touched by `read`, `write`, and `edit`. If a tracked file changes on disk externally, the next tool result or event reports the modification.

`together()` groups consecutive tool calls in a reply that can run concurrently: consecutive read-only calls or consecutive calls to tools that opt into concurrency, capped at 16 per batch. Tools declaring interactive actions always execute alone. A tool's `visibility` field determines how the model can invoke it: `both`, `direct`, `lua`, or `deferred`.

## Sandbox

The sandbox is disabled unless `jig.sandbox` is configured. Reads are permitted by default while writes are denied outside `/dev/null`. Access to jig's credential file is always denied. On macOS, the kernel sandbox enforces rules for `read`, `write`, `edit`, `display` (when reading a `path`), `skill`, and `bash`, including network and per-command rules. On Linux, jig checks file access for `read`, `write`, `edit`, `display` (when reading a `path`), and `skill`, and filters the environment passed to `bash`.

Shims are copies of the jig binary placed first on `PATH`, one per command listed in `jig.sandbox.commands`. A shim queries the core over its socket (`sandbox_run`), then either executes the real binary under its profile or exits with the denial reason. An `"ask"` rule opens an approval dialog. Each `Place` owns its own sandbox limits. A `bash` call retains the limits of the place where it started.

**Why it is this way**

- Running consecutive read-only calls concurrently speeds up inspection while keeping mutating calls serialized.
- Concurrent edits to the same file inside `jig.parallel` carry no extra lock or warning. The agent is responsible for coordinating its own parallel calls.
