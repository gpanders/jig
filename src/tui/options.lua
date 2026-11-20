---@meta
-- The options of the TUI, which `ui_attach` hooks change. `zig build`
-- installs this file next to jig.lua.

---@class jig.ui.TuiOptions
---@field marks jig.ui.TuiMarks
---@field cursor jig.ui.TuiCursor
---@field group_tool_calls boolean Whether consecutive tool calls in one reply share a single row.
---@field open_call_rows integer The most rows that the open body of a tool call shows. `0` shows all.

---@class jig.ui.TuiMarks Gutter marks, each one cell wide. Each mark uses its kind's default color unless `role` is set. Only `running` animates a spinner.
---@field user jig.Span User prompt.
---@field assistant jig.Span Assistant reply.
---@field event jig.Span Session event.
---@field running jig.Span Running tool call.
---@field done jig.Span Completed tool call.
---@field failed jig.Span Failed tool call.

---@class jig.ui.TuiCursor Editor cursor.
---@field style "block"|"beam"|"underline"
---@field blink boolean
