-- A before_request hook that adds the rules of a project to the system prompt.
--
-- init.lua runs when the core starts, in the directory of the session, so
-- the file is read once here and not for each request. The change applies
-- only to what the model is sent; the conversation stays as it was.

local rules
for _, name in ipairs({ "AGENTS.md", "CLAUDE.md" }) do
  local file = io.open(name, "r")
  if file then
    rules = file:read("a")
    file:close()
    break
  end
end

if rules then
  jig.on("before_request", function(prompt)
    return { system = prompt.system .. "\n\nThe rules of this project:\n\n" .. rules }
  end)
end
