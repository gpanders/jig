-- A tool_result hook that hides things that look like secrets before the
-- model reads a result. It sees the result of every tool, built-in or not.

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
    event.text, found = event.text:gsub(pattern, "[redacted]")
    count = count + found
  end
  if count > 0 then
    jig.notify(string.format("hid %d secret(s) from the model", count))
  end
end)
