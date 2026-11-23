-- Example tool_call hook that blocks specific bash commands.
--
-- Returning a string blocks the call and sends that message to the model as a
-- failed result. Use hooks like this to restrict commands beyond sandbox rules.

local refused = {
  { pattern = "git%s+push", why = "pushing is for the user to do; say what to push" },
  { pattern = "git%s+reset%s+%-%-hard", why = "a hard reset loses work; ask the user first" },
  { pattern = "rm%s+%-[a-z]*r[a-z]*f?%s+/%s*$", why = "this removes the root directory" },
}

jig.on("tool_call", function(_, event)
  if event.name ~= "bash" or type(event.args) ~= "table" then return nil end
  local command = event.args.command
  if type(command) ~= "string" then return nil end
  for _, rule in ipairs(refused) do
    if command:find(rule.pattern) then
      return "refused by a hook: " .. rule.why
    end
  end
  return nil
end)
