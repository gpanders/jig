-- A tool that takes the place of a built-in one and still uses it.
--
-- A tool with the name of an earlier one replaces it, and runs the earlier
-- one as `ctx.tools.bash`. Running the built-in bash through it keeps what the
-- built-in does: the sandbox, the timeout, the interrupt and the output
-- limits. A Lua tool that ran commands itself would have none of that, and
-- would run them with your rights instead of the agent's.

jig.tool {
  name = "bash",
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
  actions = jig.tools.bash.actions,

  execute = function(args, ctx)
    local changed = { command = "set -o pipefail\n" .. args.command, timeout = args.timeout, cwd = args.cwd }
    local result = ctx.tools.bash(changed)
    if result.is_error then error(result.text, 0) end
    return result.text, result.data
  end,

  -- Show the command as the model wrote it.
  render_call = function(args)
    return args.command or ""
  end,
}
