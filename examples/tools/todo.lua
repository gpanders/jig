-- A tool with arguments, state that lives as long as the core, and its own
-- look in the transcript.

-- The list lives in this module, so every call of the tool uses it. A restart
-- of the core starts with an empty list.
local items = {}

local function list()
  local lines = {}
  for id, item in ipairs(items) do
    lines[#lines + 1] = string.format("[%s] %d %s", item.done and "x" or " ", id, item.text)
  end
  return #lines > 0 and table.concat(lines, "\n") or "the list is empty"
end

local function open()
  local count = 0
  for _, item in ipairs(items) do
    if not item.done then count = count + 1 end
  end
  return count
end

local function run(args)
  if args.action == "add" then
    items[#items + 1] = { text = args.text or "", done = false }
    return string.format("added %d: %s", #items, args.text or "")
  elseif args.action == "done" then
    local item = items[args.id or 0]
    -- A failed result: nil and the message that the model reads.
    if not item then return nil, "no step " .. tostring(args.id) end
    item.done = true
    return string.format("done %d: %s", args.id, item.text)
  end
  return list()
end

jig.tool {
  name = "todo",
  description = "Keep a list of steps for the current task. Add a step, mark one done, or list them.",
  -- The JSON schema of the arguments, as sent to the model.
  parameters = {
    type = "object",
    properties = {
      action = { type = "string", enum = { "add", "done", "list" } },
      text = { type = "string", description = "The step to add." },
      id = { type = "integer", description = "The number of the step that is done." },
    },
    required = { "action" },
  },

  -- The model reads the output. Lua callers and renderresult get the result.
  advance = function(ctx, args)
    local text, err = run(args)
    if err then return nil, err end
    ctx.output(text)
    return { open = open() }
  end,

  -- What the UI shows after the name of the tool, instead of the raw JSON.
  rendercall = function(_, args)
    if args.action == "add" then return "add: " .. (args.text or "") end
    if args.action == "done" then return "done: " .. tostring(args.id) end
    return "list"
  end,

  -- The short summary beside the call, and the whole text once the user opens
  -- the call.
  renderresult = function(_, result)
    if type(result.result) ~= "table" then return nil, result.output end
    return string.format("%d open", result.result.open), result.output
  end,
}
