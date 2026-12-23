-- Example tool_result hook that redacts secret patterns from every tool result
-- before it reaches the model.

local patterns = {
  "sk%-[%w%-_]+",            -- API keys of several providers
  "ghp_%w+",                 -- GitHub tokens
  "AKIA[%u%d]+",             -- AWS access key ids
  "%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-.-%-%-%-%-%-END [%u ]*PRIVATE KEY%-%-%-%-%-",
}

jig.on("tool_result", function(_, event)
  local count = 0
  for _, pattern in ipairs(patterns) do
    local found
    event.output, found = event.output:gsub(pattern, "[redacted]")
    count = count + found
  end
  if count > 0 then
    jig.notify(string.format("hid %d secret(s) from the model", count))
  end
end)
