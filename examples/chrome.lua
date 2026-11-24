-- The footer and the borders of the editor that the TUI shows when no
-- ui_attach hook sets them, made in Lua. footer.lua and timer.lua start
-- from them.

local chrome = {}

-- The directory, with ~ for the home directory.
function chrome.directory(ctx)
  local cwd, home = ctx.cwd, ctx.home and ctx.home:gsub("/+$", "")
  if home and home ~= "" then
    if cwd == home then return "~" end
    if cwd:sub(1, #home + 1) == home .. "/" then return "~" .. cwd:sub(#home + 1) end
  end
  return cwd
end

-- Row 1 has the directory. Row 2 has the usage, the cost, how full the
-- context is, and the model.
function chrome.footer(ctx)
  local usage, parts, used = ctx.usage, {}, {}
  for _, count in ipairs({ { "↑", usage.input }, { "↓", usage.output }, { "R", usage.cache_read }, { "W", usage.cache_write } }) do
    if count[2] > 0 then parts[#parts + 1] = count[1] .. jig.ui.tokens(count[2]) end
  end
  if usage.cost > 0 then
    parts[#parts + 1] = string.format("$%.3f", usage.cost) .. (usage.unpriced > 0 and "+" or "")
  end
  if #parts > 0 then used[1] = table.concat(parts, " ") end
  if usage.context then
    local percent = usage.context.tokens * 100 / usage.context.window
    local text = string.format("%.1f%%/%s", percent, jig.ui.tokens(usage.context.window))
    local role = percent > 90 and "error" or percent > 70 and "warning" or nil
    if #used > 0 then used[#used + 1] = " " end
    used[#used + 1] = role and { text, { role = role } } or text
  end
  local model = ctx.thinking and (ctx.model .. " • " .. ctx.thinking) or ctx.model
  return { { chrome.directory(ctx) }, { #used > 0 and used or "", model } }
end

-- The top border has the activity with a spinner on the left, and the keys
-- of the actions that can run now on the right.
function chrome.editor(ctx)
  local working = ""
  local activity = ctx.activity
  if activity then
    local text = activity.progress and string.format("%s (%d%%)", activity.text, activity.progress) or activity.text
    working = " " .. jig.ui.spinner() .. (" " .. text .. " ")
  end
  local hints = {}
  for _, action in ipairs(ctx.actions) do
    if action.key then hints[#hints + 1] = action.key .. " " .. action.label end
  end
  local keys = #hints > 0 and (" " .. table.concat(hints, " · ") .. " ") or ""
  return { top = { working, { keys, { role = "hint" } } } }
end

return chrome
