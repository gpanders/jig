jig.tool {
  name = "build",
  description = "Run a build target with make.",
  parameters = {
    type = "object",
    properties = {
      target = { type = "string", description = "Build target to pass to make." },
    },
    required = { "target" },
  },
  advance = function(ctx, args)
    local res, err = jig.exec({ "make", args.target }, { cwd = ctx.cwd })
    if not res then return nil, err end
    if res.code ~= 0 then return nil, res.stdout .. res.stderr end
    return res.stdout ~= "" and res.stdout or ("built " .. args.target)
  end,
}
