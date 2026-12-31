-- Generate a short session title from the first user prompt.
-- Configure `model` to route title generation to a smaller, faster model.

local M = {
  enabled = true,
  model = nil,
  max_length = 60,
  max_output = 256,
  timeout = 30,
  system = "Write a short session title (at most 6 words) summarizing the user's request. "
    .. "Output only the title, with no quotes or trailing punctuation. "
    .. "Use sentence case: capitalize only the first word, proper nouns, and acronyms "
    .. '(for example: "Fix login redirect loop", "Add dark mode to web UI").',
}

local function clean(raw)
  local line = ""
  for part in (raw .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local trimmed = part:match("^%s*(.-)%s*$")
    if trimmed ~= "" then
      line = trimmed
      break
    end
  end
  if line == "" then return "" end

  line = line:gsub("^#+%s*", "")
  while #line >= 2 do
    local first, last = line:sub(1, 1), line:sub(-1)
    if (first == '"' and last == '"') or (first == "'" and last == "'") or (first == "`" and last == "`") then
      line = line:sub(2, -2):match("^%s*(.-)%s*$")
    else
      break
    end
  end
  line = line:gsub("[%s%.!%?%:%-;,'\"`]+$", "")

  local limit = M.max_length
  if limit and limit > 0 and utf8.len(line) and utf8.len(line) > limit then
    local cut = utf8.offset(line, limit + 1)
    if cut then line = line:sub(1, cut - 1):match("^(.-)%s*$") end
  end
  return line
end

jig.on("turn_start", function(ctx)
  if not M.enabled or not ctx.agent or ctx.agent.parent or ctx.agent.title ~= "" then return end
  local entries, total = jig.history({ agent = ctx.agent.id, kind = "user", from = 1, to = 1 })
  if not entries or total ~= 1 or not entries[1] then return end

  local model = M.model or ctx.agent.model
  if not model or model == "" then return end

  ctx.async.start(function(task_ctx)
    local reply = jig.models.text({
      model = model,
      system = M.system,
      prompt = entries[1].text,
      thinking = "off",
      max_output = M.max_output,
      timeout = M.timeout,
    })
    if not reply then return end

    local title = clean(reply.text)
    if title ~= "" and task_ctx.agent and task_ctx.agent.title == "" then task_ctx.set("title", title) end
  end)
end)

return M
