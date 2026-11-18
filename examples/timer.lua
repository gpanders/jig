-- Shows how long the run has gone on after the activity in the border of
-- the editor, such as "Working 1:23".

local started
local default = jig.ui.editor

function jig.ui.editor(ctx)
  local borders = default(ctx)
  if not ctx.activity then
    started = nil
    return borders
  end
  started = started or ctx.now
  local seconds = math.floor(ctx.now - started)
  borders.top[1] = borders.top[1] .. string.format("%d:%02d ", seconds // 60, seconds % 60)
  return borders, { expires = started + seconds + 1 }
end
