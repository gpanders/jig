---@meta
-- The options of the TUI, which `ui_attach` hooks change. `zig build`
-- installs this file next to jig.lua.

---@class jig.ui.TuiOptions
---@field marks jig.ui.TuiMarks
---@field cursor jig.ui.TuiCursor
---@field open_call_rows integer Maximum rows shown in an expanded tool call body (`0` shows all).
---@field footer jig.Segment[][]? Rows below the editor. Nil shows the directory, the usage and the model.
---@field editor jig.ui.TuiEditor? Borders of the editor. Nil shows the activity and the keys of the actions that can run now.

---@class jig.ui.TuiMarks Gutter marks, each one cell wide. Each mark uses its kind's default color unless `role` is set. Only `running` animates a spinner.
---@field user jig.Span User prompt.
---@field assistant jig.Span Assistant reply.
---@field event jig.Span Session event.
---@field running jig.Span Running tool call.
---@field done jig.Span Completed tool call.
---@field failed jig.Span Failed tool call.

---@class jig.ui.TuiEditor Borders of the editor.
---@field top jig.Segment[]?
---@field bottom jig.Segment[]?

---@class jig.ui.TuiCursor Editor cursor.
---@field style "block"|"beam"|"underline"
---@field blink boolean
