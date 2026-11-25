-- Adds elapsed run time after the activity in the TUI editor's top border,
-- such as "Working 1:23".

local started

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  local activity = ui.options.editor.top[1]
  ui.options.editor.top[1] = function(ctx)
    if not ctx.activity then
      started = nil
      return activity
    end
    started = started or ctx.now
    local seconds = math.floor(ctx.now - started)
    -- Call again when the shown second changes.
    return activity .. string.format("%d:%02d ", seconds // 60, seconds % 60),
      { expires = started + seconds + 1 }
  end
end)
