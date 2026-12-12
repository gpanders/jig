-- A tool that runs as a background job by default and reports back when the build finishes.
jig.tool {
  name = "build",
  description = "Run a build target in the background and report its result as an event.",
  parameters = {
    type = "object",
    properties = {
      target = { type = "string", description = "Build target to pass to make." },
      background = { type = "boolean", default = true, description = "Pass false to wait for the build." },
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
