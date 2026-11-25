---@meta
-- TUI options modified by `ui_attach` hooks. `zig build` installs this file
-- next to `jig.lua`.

---@alias jig.ui.TuiFooterFn fun(ctx: jig.UiContext): (jig.Segment[][]?, jig.Expiry?)
---@alias jig.ui.TuiEditorFn fun(ctx: jig.UiContext): (jig.ui.TuiEditor?, jig.Expiry?)

---@class jig.ui.TuiOptions
---@field marks jig.ui.TuiMarks
---@field cursor jig.ui.TuiCursor
---@field open_call_rows integer Maximum rows shown in an expanded tool call body (`0` shows all).
---@field footer (jig.Segment[][]|jig.ui.TuiFooterFn)? Rows below the editor. Defaults to template rows for directory, usage, and model. Strings expand `$var` and conditional `(...)` groups.
---@field editor (jig.ui.TuiEditor|jig.ui.TuiEditorFn)? Editor borders. Defaults to template rows for activity and action hints. Strings expand `$var` and conditional `(...)` groups.

---@class jig.ui.TuiMarks Gutter marks, each one cell wide. Each mark uses its kind's default color unless `role` is set. Only `running` animates a spinner.
---@field user jig.Span User prompt.
---@field assistant jig.Span Assistant reply.
---@field event jig.Span Session event.
---@field running jig.Span Running tool call.
---@field done jig.Span Completed tool call.
---@field failed jig.Span Failed tool call.

---@class jig.ui.TuiEditor Editor borders.
---@field top jig.Segment[]?
---@field bottom jig.Segment[]?

---@class jig.ui.TuiCursor Editor cursor.
---@field style "block"|"beam"|"underline"
---@field blink boolean
