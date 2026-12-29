-- Adds the time of the run after the activity in the TUI editor's top
-- border, such as "Working 1m 23s".

local timers = {}

local function format(seconds)
  if seconds < 60 then return ("%ds"):format(seconds) end
  if seconds < 3600 then return ("%dm %02ds"):format(seconds // 60, seconds % 60) end
  return ("%dh %02dm"):format(seconds // 3600, seconds // 60 % 60)
end

jig.on("turn_start", function(ctx)
  local id = ctx.agent.id
  local started = ctx.now
  local function tick(c)
    jig.vars.set("elapsed", format(math.max(0, math.floor(c.now - started))), { agent = id })
    timers[id] = c.after(1, tick)
  end
  if timers[id] then timers[id]:cancel() end
  tick(ctx)
end)

local function clear(ctx)
  local id = ctx.agent.id
  if timers[id] then timers[id]:cancel() end
  timers[id] = nil
  jig.vars.set("elapsed", nil, { agent = id })
end

jig.on("turn_end", clear)
jig.on("agent_quiescent", clear)

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  local activity = ui.options.editor.top[1]
  ui.options.editor.top[1] = (activity:gsub(" %)$", "( $var.elapsed) )"))
end)
