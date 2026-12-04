-- A tool that extends a built-in one and still uses it.
--
-- Setting `extends = "bash"` inherits fields like `actions` and renderers from
-- the earlier bash tool and replaces it in place. Running the built-in bash
-- through `ctx.tools.bash` keeps what the built-in does: the sandbox, the
-- timeout, the interrupt and the output limits. A Lua tool that ran commands
-- itself would have none of that, and would run them with your rights instead
-- of the agent's.

jig.tool {
  extends = "bash",
  description = "Run a command with bash in cwd. The command runs with `set -o pipefail`, so a failure in a pipe fails the command. Stdin is empty and stdout and stderr are merged. timeout is whole seconds.",
  parameters = {
    type = "object",
    properties = {
      command = { type = "string", description = "Command to run with bash." },
      timeout = { type = "integer", minimum = 1, maximum = 1800, description = "Seconds before the process group is killed." },
      cwd = { type = "string", description = "Working directory for the command." },
    },
    required = { "command", "timeout", "cwd" },
  },

  execute = function(ctx, args)
    local changed = { command = "set -o pipefail\n" .. args.command, timeout = args.timeout, cwd = args.cwd }
    return ctx.tools.bash.execute(changed)
  end,
}
