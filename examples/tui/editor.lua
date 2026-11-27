-- Adds the time of the run after the activity in the TUI editor's top
-- border, such as "Working 1m 23s".

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  local activity = ui.options.editor.top[1]
  ui.options.editor.top[1] = (activity:gsub(" %)$", "( ${run.started|elapsed}) )"))
end)
