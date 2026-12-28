local count = {}
jig.on("turn_start", function(ctx) count[ctx.agent.id] = 0 end)
jig.on("tool_call", function(ctx, event)
  if event.name ~= "bash" then return end
  local n = (count[ctx.agent.id] or 0) + 1
  count[ctx.agent.id] = n
  if n > 1 then return "Only one shell command may run per run." end
end)
