-- Nudge an agent for a short progress note after a long quiet stretch of tool
-- calls. Counts calls and elapsed time since the last assistant text (thinking
-- does not count as text) and appends an ephemeral event to one request only.

local M = {
  enabled = true,
  calls = 15,
  minutes = 3,
  children = false,
  message = "You've made several tool calls without a note to the user. "
    .. "Before your next calls, write one short sentence on what you've found and what's next.",
}

local runs = {}

local function active_for(ctx)
  if not M.enabled or not ctx.agent then return false end
  if ctx.agent.parent and not M.children then return false end
  return true
end

jig.on("turn_start", function(ctx)
  if not active_for(ctx) then return end
  local last = jig.history({ agent = ctx.agent.id, from = -1 })
  runs[ctx.agent.id] = {
    start_id = last and last[1] and last[1].id or nil,
    last_text_id = nil,
    quiet_since = ctx.now,
    nudged = false,
  }
end)

jig.on("step_start", function(ctx, event)
  if not active_for(ctx) then return end
  local state = runs[ctx.agent.id]
  if not state then return end

  local entries = jig.history({ agent = ctx.agent.id, kind = "assistant", from = state.last_text_id or state.start_id })
  if not entries then return end

  local quiet_calls = 0
  for _, entry in ipairs(entries) do
    if entry.text:match("%S") then
      quiet_calls = 0
      if entry.id ~= state.last_text_id then
        state.last_text_id = entry.id
        state.quiet_since = ctx.now
        state.nudged = false
      end
    end
    quiet_calls = quiet_calls + #(entry.calls or {})
  end

  if quiet_calls == 0 or state.nudged then return end
  local hit_calls = M.calls and quiet_calls >= M.calls
  local hit_time = M.minutes and (ctx.now - state.quiet_since) >= M.minutes * 60
  if hit_calls or hit_time then
    state.nudged = true
    table.insert(event.messages, { name = "progress.nudge", text = M.message })
  end
end)

jig.on("turn_end", function(ctx)
  if ctx.agent then runs[ctx.agent.id] = nil end
end)

return M
