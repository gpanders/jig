# Sandbox

The sandbox is disabled by default (`jig.sandbox = nil`). Assign a table to `jig.sandbox` to enable it. If `jig.sandbox` is set to an invalid non-nil value, Jig reports a notice and activates a sandbox with no user rules.

```lua
jig.sandbox = {
  write = {
    allow = { ".", "/tmp" },
    deny = { "**/.env", ".git/hooks", jig.paths.config },
  },
  read = { deny = { "~/.ssh", "~/.aws" } },
  env = { allow = { "TERM", "EDITOR", "USER" } },
}
```

## Platform support

- On macOS, the sandbox restricts `read`, `write`, `edit`, `display` (when reading a `path`), and `bash` commands (file access, environment variables, network access, and per-command rules).
- On other systems, the sandbox restricts file access for `read`, `write`, `edit`, and `display` (when reading a `path`) and filters environment variables (`env.allow`) for `bash`. OS-level command sandboxing, `network`, and `commands` rules do not apply.

## Default rules and path matching

When the sandbox is enabled:

- Reads are allowed by default.
- Writes are denied by default, except `/dev/null`.
- Jig's credential file (`auth.json`) is always denied for both reads and writes and cannot be reopened by any rule.
- The directory where a session keeps long command output is always readable and never writable, so the model can read output files referenced in tool result notes.
- On macOS, a write deny also blocks renaming or removing ancestor directories above the denied path.
- On macOS, a command can send signals only to its child processes and to other processes in its sandbox. Each `bash` call has a separate sandbox. To stop a process that an earlier call started, use `job__stop`, or `jig session stop` for a Jig session.

Path patterns may be absolute, relative to `~` (home directory), or relative to the agent's working directory. Each agent's tools and commands use its directory's rules, so `"."` is the working directory of the agent running the tool.

- `*` and `?` match within one path segment.
- `**` matches across path segments.
- Every pattern also covers everything below a matched path.

When multiple rules match a path, precedence is:

1. Fixed system rules (such as the credential file) always win.
2. The rule with the longer resolved absolute path before its first wildcard wins.
3. On equal prefix length, a per-command rule wins over a base rule.
4. On equal prefix length and rank, `deny` wins over `allow`.

The `cd` tool moves an agent to another directory. The agent then gets that directory's rules. If the agent may not write in the new directory and it is outside the agent's working directory, Jig asks the user first. "Yes, for this session" also allows later moves to that directory and the directories below it until the session changes.

## Environment and network

Commands always receive `PATH`, `HOME`, `TMPDIR`, `LANG`, and the seven POSIX `LC_*` variables (`LC_ALL`, `LC_COLLATE`, `LC_CTYPE`, `LC_MESSAGES`, `LC_MONETARY`, `LC_NUMERIC`, `LC_TIME`). They also receive `JIG_SESSION_ID`, `JIG_MODEL`, and `JIG_THINKING` from Jig.

Every other variable requires `env.allow`, which supports `*`, `?`, and `**` wildcards. This keeps provider API keys out of shell commands.

`network` defaults to `"open"`. Set `network = "none"` to block network access for commands (macOS). A per-command rule may override `network`.

## Denial notices

When the sandbox blocks a command operation on macOS, Jig appends a note to the tool result. If a static entry in `commands` permits that operation, the note includes a hint:

```text
[sandbox denied a write to .jj/repo/op_heads by touch; jj may write there]
```

Function entries in `commands` do not produce hints.

## Per-command rules

Define rules for specific commands in `commands`:

```lua
jig.sandbox = {
  write = { allow = { "." }, deny = { "~/**/.jj" } },
  commands = {
    jj = { write = { allow = { "~/**/.jj" } }, env = { allow = { "JJ_EDITOR" } } },
    curl = "deny",
    timeout = { "deny", { reason = "use the timeout of bash" } },
  },
}
```

Each entry in `commands` may be:

- A rules table (`read`, `write`, `network`, `env`). Nested `commands` are not allowed.
- `"deny"` or `{ "deny", { reason = "..." } }` (sends `reason` to the model)
- `"ask"` or `{ "ask", rules }`
- A function `function(ctx, run)` that decides each time the command starts

Per-command behavior:

- Command rules merge with the base policy. On equal prefix length, a command rule overrides a base rule (allowing `jj` to write `.jj`). A broader command rule never lifts a narrower base deny (such as `~/.ssh`).
- Rules apply per process and its children, not per shell command line. In `jj log | tee .jj/x`, `jj` gets its rules and `tee` gets the base rules.
- Per-command rules apply to commands resolved through `PATH`. On macOS, the base sandbox also blocks running shimmed binaries directly by path (such as `/usr/bin/curl`), so they cannot bypass the shim.
- If the base sandbox allows writing to a command's executable, Jig reports a notice and applies no command rules to that command.
- Once a process enters a command's own sandbox, child commands run directly under that command's sandbox without re-evaluating inner `commands` entries.

## Interactive and dynamic rules

```lua
local jj = { write = { allow = { "~/**/.jj" } } }

jig.sandbox = {
  write = { allow = { "." }, deny = { "~/**/.jj" } },
  commands = {
    gh = "ask",
    jj = function(_, run)
      if run.args[1] == "git" and run.args[2] == "push" then
        return { "ask", jj }
      end
      return jj
    end,
  },
}
```

- `"ask"` opens a confirmation dialog each time the command starts. Confirming runs the command with the base rules, or with `rules` for `{ "ask", rules }`. Declining denies the command. While no UI is attached, the dialog waits for one. If the command exits before the user answers (for example, on timeout), the dialog closes. If the `bash` call that ran the command ends first, the dialog closes and the command is denied. An `"ask"` command that starts after its `bash` call ended is denied without a dialog.
- A function receives `ctx` and `run = { command, args, cwd, call }`. `args` holds the arguments after the command name. `call` holds the number assigned to the `bash` call that started the command, or `nil` when unset.
- A dialog that the function returns closes when the command exits. It stays open when only the `bash` call ends.
- The function yields on waiting calls (such as `jig.exec`) without blocking the UI or other hooks.
- The function may return `nil` (use base rules), `"deny"`, `{ "deny", { reason? } }`, `"ask"`, `{ "ask", rules }`, a dialog handle (from `jig.ui.dialog`), `{ dialog, rules }`, or a rules table. It cannot return another function.
- When returning a dialog, a `nil` result from the dialog's `execute` function allows the command with base rules (or `rules` for `{ dialog, rules }`). Without `execute`, any answer allows it. A string result or a cancel denies the command.
- If the command exits while the function or dialog waits, Jig stops the wait and closes the dialog.
- If the function raises an error or returns an invalid value, Jig denies the command. Jig also reports the error as a notice and writes it to the command's standard error.

## Protecting Jig itself

Denying writes to `jig.paths.config` prevents the agent from editing `init.lua`. Allowing writes to `jig.paths.config` or `jig.paths.program` lets the agent modify code that runs outside the sandbox on the next restart. Review such changes before restarting.

See `examples/sandbox.lua` for a starting policy.
