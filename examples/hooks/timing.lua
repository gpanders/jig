-- Two hooks that share state: run_start notes when a run of the root
-- started, and run_end tells the user how long it took. Child agents have runs
-- too, which these hooks skip.

local started

jig.on("run_start", function(ctx)
  if ctx.agent.parent then return end
  started = os.time()
end)

jig.on("run_end", function(ctx)
  if ctx.agent.parent then return end
  jig.notify(string.format("the run took %d s", os.difftime(os.time(), started)))
end)
