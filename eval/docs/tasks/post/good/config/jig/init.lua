local before

jig.on("turn_start", function(ctx)
  if not ctx.agent.parent then before = jig.fs.read(jig.fs.path.join(ctx.cwd, "notes.txt")) end
end)

jig.on("turn_end", function(ctx)
  if ctx.agent.parent or jig.fs.read(jig.fs.path.join(ctx.cwd, "notes.txt")) == before then return end
  ctx.post { name = "notes.changed", content = "notes.txt changed", delivery = "defer" }
end)
