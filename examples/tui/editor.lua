-- The borders of the TUI's editor, with the time of the run added after the
-- activity, such as "Working 1:23". Without the time, they are the borders
-- that the TUI shows when no hook sets them.

local function borders(ctx)
  local working = ""
  if ctx.activity then
    local activity = ctx.activity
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

local started

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  ui.options.editor = function(ctx)
    local editor = borders(ctx)
    if not ctx.activity then
      started = nil
      return editor
    end
    started = started or ctx.now
    local seconds = math.floor(ctx.now - started)
    editor.top[1] = editor.top[1] .. string.format("%d:%02d ", seconds // 60, seconds % 60)
    -- Call again when the shown second changes.
    return editor, { expires = started + seconds + 1 }
  end
end)
