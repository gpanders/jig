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

  execute = function(ctx, args)
    args.description = nil
    return ctx.tools.bash.execute(args)
  end,

  render_call = function(ctx, args)
    local summary, expanded = ctx.tools.bash.render_call(args)
    if args.description and args.description ~= "" then
      return args.description, expanded
    end
    return summary, expanded
  end,
}
