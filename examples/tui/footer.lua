-- Sets a two-row TUI footer showing the working directory, token usage, cache
-- hit rate, context fullness, and active model.

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  ui.options.footer = {
    { "$cwd" },
    {
      {
        "(↑$usage.input )(↓$usage.output )(R$usage.cache_read )(W$usage.cache_write )(\\$$usage.cost )",
        { "($usage.context.percent%/$usage.context.window)", { role = "$usage.context.role" } },
      },
      { "(cache $usage.cache_hit%)", { role = "muted" } },
      "$model( • $thinking)",
    },
  }
end)
