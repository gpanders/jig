-- Two hooks that share state: run_start notes when a run started, and
-- run_end tells the user how long it took.

local started

jig.on("run_start", function()
  started = os.time()
end)

jig.on("run_end", function()
  jig.notify(string.format("the run took %d s", os.difftime(os.time(), started)))
end)
