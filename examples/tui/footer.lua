-- Adds the cache hit rate to the TUI's footer, between the usage and the model.

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  ui.options.footer = function(ctx)
    local rows = ui.defaults.footer(ctx)
    local hit = ctx.usage.cache_hit
    if hit then
      table.insert(rows[2], 2, { string.format("cache %d%%", hit * 100 // 1), { role = "muted" } })
    end
    return rows
  end
end)
