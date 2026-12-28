-- Two hooks that share state: turn_start notes when a turn of the root
-- started, and turn_end tells the user how long it took. Child agents have turns
-- too, which these hooks skip.

local started

jig.on("turn_start", function(ctx)
  if ctx.agent.parent then return end
  started = os.time()
end)

jig.on("turn_end", function(ctx)
  if ctx.agent.parent then return end
  jig.notify(string.format("the turn took %d s", os.difftime(os.time(), started)))
end)
