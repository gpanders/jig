-- Shows how long the run has gone on after the activity in the top border
-- of the editor of the TUI, such as "Working 1:23".

local chrome = require("chrome")
local started

jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  ui.options.editor = function(ctx)
    local borders = chrome.editor(ctx)
    if not ctx.activity then
      started = nil
      return borders
    end
    started = started or ctx.now
    local seconds = math.floor(ctx.now - started)
    borders.top[1] = borders.top[1] .. string.format("%d:%02d ", seconds // 60, seconds % 60)
    return borders, { expires = started + seconds + 1 }
  end
end)
