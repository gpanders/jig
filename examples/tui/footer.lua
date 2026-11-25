-- Adds the cache hit rate to the TUI's footer, between the usage and the model.

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  table.insert(ui.options.footer[2], 2, { "(cache $usage.cache_hit%)", { role = "muted" } })
end)
