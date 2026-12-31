local bash = jig.tools.bash
jig.tool {
  extends = "bash",
  advance = function(ctx, args, state)
    if args.command == "fail" then
      ctx.output("partial")
      return nil, "failed"
    end
    if args.command == "stage" then
      if state == nil then return "offer", nil, 1 end
      return "resumed"
    end
    if args.command == "posts" then
      for _, visibility in ipairs { "both", "agent", "user" } do
        assert(ctx.post { text = "for " .. visibility, visibility = visibility, data = false })
      end
      assert(ctx.post { name = "sample.tag", data = 42 })
      return "posted"
    end
    return bash(args, ctx.output)
  end,
  renderresult = function(_, result)
    return "Sample", "Rendered body"
  end,
}

jig.on("tool_result", function(_, event)
  if event.call.name == "bash" and event.call.args.command == "printf rich" then
    event.details = 7
  end
end)
