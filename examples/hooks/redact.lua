-- Example tool_result hook that redacts secret patterns from every tool result
-- before it reaches the model.

local patterns = {
  "sk%-[%w%-_]+",            -- API keys of several providers
  "ghp_%w+",                 -- GitHub tokens
  "AKIA[%u%d]+",             -- AWS access key ids
  "%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-.-%-%-%-%-%-END [%u ]*PRIVATE KEY%-%-%-%-%-",
}

local function redact_string(text)
  local count = 0
  for _, pattern in ipairs(patterns) do
    local found
    text, found = text:gsub(pattern, "[redacted]")
    count = count + found
  end
  return text, count
end

local function redact_value(value)
  if type(value) == "string" then return redact_string(value) end
  if type(value) ~= "table" then return value, 0 end
  local total = 0
  for k, v in pairs(value) do
    local next_v, found = redact_value(v)
    if found > 0 then
      value[k] = next_v
      total = total + found
    end
  end
  return value, total
end

jig.on("tool_result", function(_, event)
  local out_count
  event.output, out_count = redact_string(event.output)
  local details_count = 0
  if event.details ~= nil then
    event.details, details_count = redact_value(event.details)
  end
  local count = math.max(out_count, details_count)
  if count > 0 then
    jig.notify(string.format("hid %d secret(s) from the model", count))
  end
end)
