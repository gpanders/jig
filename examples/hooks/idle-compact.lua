-- Compact the root session after it stays idle with a large context.

local M = {
  enabled = true,
  threshold = 0.5,
  delay = 1800,
  instructions = nil,
}

local timers = {}
local compacted_at = {}

local function cancel(id)
  local timer = timers[id]
  if timer then
    timer:cancel()
    timers[id] = nil
  end
end

local function tail_entry(ctx)
  local entries = ctx.history({ from = -1, to = -1 })
  return entries and entries[1] or nil
end

local function over_threshold(ctx)
  local usage = ctx.usage()
  local context = usage and usage.context
  if not context or not context.window or context.window <= 0 then
    return false
  end
  return context.tokens >= context.window * M.threshold
end

jig.on("run_start", function(ctx)
  if not ctx.agent or ctx.agent.parent then return end
  cancel(ctx.agent.id)
end)

jig.on("run_end", function(ctx)
  if not ctx.agent or ctx.agent.parent then return end
  local id = ctx.agent.id
  cancel(id)
  if not M.enabled or M.delay < 0 then return end
  if not over_threshold(ctx) then return end

  local tail = tail_entry(ctx)
  if tail and (tail.kind == "summary" or compacted_at[id] == tail.id) then return end

  timers[id] = ctx.after(M.delay, function(tctx)
    timers[id] = nil
    if not M.enabled or not over_threshold(tctx) then return end
    local current = tail_entry(tctx)
    if current and (current.kind == "summary" or compacted_at[id] == current.id) then return end
    local opts = M.instructions and { instructions = M.instructions } or nil
    if tctx.compact(opts) then
      compacted_at[id] = current and current.id or nil
    end
  end)
end)

return M
