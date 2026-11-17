-- Two hooks that share state: before_request notes when a prompt started,
-- and run_end tells the user how long it took.

local started

jig.on("before_request", function()
  -- A prompt makes one request for each round of tool calls; only the first counts.
  started = started or os.time()
end)

jig.on("run_end", function()
  if not started then return end
  jig.notify(string.format("the prompt took %d s", os.difftime(os.time(), started)))
  started = nil
end)
