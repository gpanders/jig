-- A tool that extends the bash before it: the model describes each command,
-- and the call shows the description, then the command once open.

local bash = jig.tools.bash
local parameters = bash.parameters
parameters.properties.description = { type = "string", description = "What the command does, in a few words, for the user." }
table.insert(bash.prompt, "Give each bash command a short `description` for the user.")

jig.tool {
  name = "bash",
  description = bash.description,
  prompt = bash.prompt,
  parameters = parameters,
  actions = bash.actions,

  execute = function(args, ctx)
    args.description = nil
    local result = ctx.tools.bash(args)
    if result.is_error then error(result.text, 0) end
    return result.text, result.data
  end,

  render_call = function(args)
    if args.action == "output" then return "output of job " .. tostring(args.job) end
    if args.action == "stop" then return "stop job " .. tostring(args.job) end
    local command = args.command or ""
    if args.description and args.description ~= "" then
      return args.description, "$ " .. command
    end
    return command
  end,
}
