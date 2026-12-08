# 10. Tools and sandbox

jig has these built-in tools. The agent and job tools come from `tools/agent.zig` and `tools/job.zig`.

| Tool | Purpose |
| --- | --- |
| `read` | Read a text file or an image. |
| `write` | Create or replace a file atomically. |
| `edit` | Apply exact text replacements atomically. |
| `bash` | Run a command with `bash -c`. Output streams while it runs. Actions: `bash.stop`, `bash.background`. |
| `cd` | Change the calling agent's working directory. |
| `lua` | Run Lua in a throwaway VM that calls other tools (`jig.tools`, `jig.parallel`). Its sandbox allows only the safe parts of the standard library. |
| `agent/spawn`, `agent/message`, `agent/interrupt` | Start and steer child agents (section 5). |
| `job/status`, `job/output`, `job/wait`, `job/stop` | Read, wait on or stop background jobs. |

`write` and `edit` keep symlinks and permissions. They refuse special files and files with more than one hard link. jig tracks the files that `read`, `write` and `edit` touch. If one changes on disk, the next tool result or event reports the change.

`together()` decides which calls of a reply run at once: consecutive read-only calls, and consecutive calls of a tool that allows it, at most 16. A tool with actions always runs alone. A tool's `visibility` determines where the model can invoke it: `both`, `direct`, `lua`, or `deferred`.

## Sandbox

The sandbox is off unless `jig.sandbox` is set. Reads are allowed by default. Writes are denied except `/dev/null`. jig's credential file is always denied. On macOS the kernel enforces the sandbox for read, write, edit and bash, with network and per-command rules too. Elsewhere jig checks file access for read, write and edit and filters the environment of bash.

Shims are copies of the jig binary, one for each command in `jig.sandbox.commands`, placed first on PATH. A shim asks the core over its socket (`sandbox_run`), then runs the real command under its own profile or exits with the reason. An "ask" rule opens a dialog. Each place has its own limits, and a bash call keeps the limits of the place where it started.

**Why it is this way**

- Consecutive read-only calls run in parallel, and calls that change things run one at a time.
- Two edits to one file in `jig.parallel` get no lock or warning. The agent is trusted (Greg).
