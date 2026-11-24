-- Adds how much of the prompts came from the cache to the footer of the
-- TUI, between the usage and the model.

local chrome = require("chrome")

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  ui.options.footer = function(ctx)
    local rows = chrome.footer(ctx)
    local hit = ctx.usage.cache_hit
    if hit then
      table.insert(rows[2], 2, { string.format("cache %d%%", hit * 100 // 1), { role = "muted" } })
    end
    return rows
  end
end)
