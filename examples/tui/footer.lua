-- The footer of the TUI, with the cache hit rate added between the usage
-- and the model. Without the cache hit rate, it is the footer that the TUI
-- shows when no hook sets one.

local function directory(ctx)
  local cwd, home = ctx.cwd, ctx.home and ctx.home:gsub("/+$", "")
  if home and home ~= "" then
    if cwd == home then return "~" end
    if cwd:sub(1, #home + 1) == home .. "/" then return "~" .. cwd:sub(#home + 1) end
  end
  return cwd
end

local function usage(ctx)
  local counts, segment = {}, {}
  for _, count in ipairs({
    { "↑", ctx.usage.input },
    { "↓", ctx.usage.output },
    { "R", ctx.usage.cache_read },
    { "W", ctx.usage.cache_write },
  }) do
    if count[2] > 0 then counts[#counts + 1] = count[1] .. jig.ui.tokens(count[2]) end
  end
  if ctx.usage.cost > 0 then
    counts[#counts + 1] = string.format("$%.3f", ctx.usage.cost) .. (ctx.usage.unpriced > 0 and "+" or "")
  end
  if #counts > 0 then segment[1] = table.concat(counts, " ") end
  local context = ctx.usage.context
  if context then
    local percent = context.tokens * 100 / context.window
    local text = string.format("%.1f%%/%s", percent, jig.ui.tokens(context.window))
    local role = percent > 90 and "error" or percent > 70 and "warning" or nil
    if #segment > 0 then segment[#segment + 1] = " " end
    segment[#segment + 1] = role and { text, { role = role } } or text
  end
  -- An empty table is a JSON object, so an empty segment is "".
  return #segment > 0 and segment or ""
end

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  ui.options.footer = function(ctx)
    local model = ctx.thinking and (ctx.model .. " • " .. ctx.thinking) or ctx.model
    local bottom = { usage(ctx), model }
    local hit = ctx.usage.cache_hit
    if hit then
      table.insert(bottom, 2, { string.format("cache %d%%", hit * 100 // 1), { role = "muted" } })
    end
    return { { directory(ctx) }, bottom }
  end
end)
