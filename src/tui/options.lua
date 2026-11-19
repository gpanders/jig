---@meta
-- The options of the TUI, which `ui_attach` hooks change. `zig build`
-- installs this file next to jig.lua.

---@class jig.ui.TuiOptions
---@field marks jig.ui.TuiMarks
---@field cursor jig.ui.TuiCursor
---@field group_tool_calls boolean Whether the tool calls of one reply that follow each other share a row.

---@class jig.ui.TuiMarks The marks in the gutter, each one cell wide. A mark has the color of its kind unless its span gives a role.
---@field user jig.Span A prompt.
---@field assistant jig.Span A reply.
---@field event jig.Span Something that happened, which the model hears.
---@field running jig.Span A tool call that runs. A spinner turns.
---@field done jig.Span A tool call that ended.
---@field failed jig.Span A tool call that failed.

---@class jig.ui.TuiCursor The cursor in the prompt.
---@field style "block"|"beam"|"underline"
---@field blink boolean
