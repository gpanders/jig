-- Adds how much of the prompts came from the cache to the footer of jig,
-- between the usage and the model.

local default = jig.ui.footer

function jig.ui.footer(ctx)
  local rows = default(ctx)
  local hit = ctx.usage.cache_hit
  if hit then
    table.insert(rows[2], 2, { { string.format("cache %d%%", hit * 100 // 1), { role = "muted" } } })
  end
  return rows
end
