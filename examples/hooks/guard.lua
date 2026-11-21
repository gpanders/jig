-- A tool_call hook that refuses some commands before they run.
--
-- A reason that the hook returns becomes a failed result, so the model reads
-- why and can ask the user instead. The sandbox limits what a command can
-- touch. A hook like this one limits what the model may run.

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
