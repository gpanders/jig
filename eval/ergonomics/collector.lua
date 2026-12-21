local function collect(ctx, event)
  local call, result = event.call, event.details
  if not call.id or call.origin == "extension" or type(result) ~= "table" then return end
  local facts = { id = call.id }
  local found = false
  for _, key in ipairs({ "job", "code", "last", "truncated", "killed", "signal" }) do
    local value = result[key]
    if type(value) == "number" or type(value) == "boolean" or type(value) == "string" then
      facts[key] = value
      found = true
    end
  end
  if found then ctx.post({ name = "eval.result", data = facts, wake = false }) end
end

jig.on("tool_result", function(ctx, event) pcall(collect, ctx, event) end)
