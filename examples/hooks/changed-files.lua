-- Add a note for the model when a file that it read, edited or wrote changes
-- or is deleted, so that the model reads the file again before it edits it.
-- The check runs before each request. Each change is noted once, in that
-- request only.

local M = {
  enabled = true,
  tools = { read = true, edit = true, write = true },
}

local files = {}

local function version(path)
  local info = jig.fs.stat(path)
  if not info then return nil end
  return info.size .. ":" .. info.mtime
end

jig.on("tool_result", function(ctx, event)
  if not M.enabled or not ctx.agent or event.is_error then return end
  if not M.tools[event.call.name] then return end
  local path = event.call.args and event.call.args.path
  if type(path) ~= "string" then return end
  local full = jig.fs.path.resolve(ctx.cwd, jig.fs.path.expand(path))
  local seen = files[ctx.agent.id] or {}
  files[ctx.agent.id] = seen
  seen[full] = version(full)
end)

jig.on("turn_start", function(ctx, event)
  if not M.enabled or not ctx.agent then return end
  local seen = files[ctx.agent.id]
  if not seen then return end

  local names = {}
  for full, known in pairs(seen) do
    if version(full) ~= known then
      seen[full] = nil
      table.insert(names, jig.fs.path.relative(ctx.cwd, full))
    end
  end
  if #names == 0 then return end

  table.sort(names)
  local list = table.concat(names, ", ")
  local text
  if #names == 1 then
    text = "[1 file you read changed since you read it: " .. list .. ". Read it again before you edit it.]"
  else
    text = "[" .. #names .. " files you read changed since you read them: " .. list
      .. ". Read them again before you edit them.]"
  end
  table.insert(event.messages, { name = "changed_files.note", text = text })
end)

return M
