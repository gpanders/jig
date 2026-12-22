local before

jig.on("run_start", function(ctx)
  if not ctx.agent.parent then before = ctx.fs.read("notes.txt") end
end)

jig.on("run_end", function(ctx)
  if ctx.agent.parent or ctx.fs.read("notes.txt") == before then return end
  ctx.post { name = "notes.changed", text = "notes.txt changed", delivery = "defer" }
end)
