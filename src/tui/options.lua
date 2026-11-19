---@meta
-- The options of the TUI, which `ui_attach` hooks change. `zig build`
-- installs this file next to jig.lua.

---@class jig.ui.TuiOptions
---@field marks jig.ui.TuiMarks
---@field cursor jig.ui.TuiCursor
---@field groups jig.ui.TuiGroups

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

---@class jig.ui.TuiGroups How the tool calls of one reply that follow each other share a row.
---@field enabled boolean
---@field mixed boolean Whether calls of different tools share a row.
---@field format? string The text of the row. `{tools}` is each tool with its count, such as "read ×2 · bash", `{calls}` the first line of each call, and `{count}` how many calls there are. Nil shows `{tools}`, then `{calls}` when every call is of one tool.
