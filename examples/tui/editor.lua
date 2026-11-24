-- Adds elapsed run time after the activity in the TUI editor's top border,
-- such as "Working 1:23".

local started

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  ui.options.editor = function(ctx)
    local editor = ui.defaults.editor(ctx)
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
