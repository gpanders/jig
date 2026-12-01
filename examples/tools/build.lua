-- A tool that always runs as a background job and reports back when the build finishes.
jig.tool {
  name = "build",
  description = "Run a build target in the background and report its result as an event.",
  background = "always",
  parameters = {
    type = "object",
    properties = {
      target = { type = "string", description = "Build target to pass to make." },
    },
    required = { "target" },
  },
  execute = function(ctx, args)
    local res, err = ctx.exec({ "make", args.target })
    if not res then return nil, err end
    if res.code ~= 0 then return nil, res.stdout end
    return res.stdout ~= "" and res.stdout or ("built " .. args.target)
  end,
}
