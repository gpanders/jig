---@meta
-- TUI options modified by `ui_attach` hooks. `zig build` installs this file
-- next to `jig.lua`.

---@class jig.ui.TuiOptions
---@field marks jig.ui.TuiMarks
---@field cursor jig.ui.TuiCursor
---@field open_call_rows integer Maximum rows shown in an expanded tool call body (`0` shows all).
---@field thinking "hidden"|"collapsed"|"expanded" How thinking blocks show when the UI attaches. Defaults to `"hidden"`.
---@field tools "coalesced"|"collapsed"|"expanded" How tool calls show when the UI attaches. Defaults to `"coalesced"`.
---@field divider integer Seconds. A prompt that comes more than this long after the latest time above it has a rule with its time. `0` shows no rules. Defaults to `900`.
---@field timestamps boolean Whether each prompt, reply and tool call shows its time at the right edge. Defaults to `false`.
---@field footer jig.Segment[][]? Rows below the editor. Defaults to empty. Strings expand `$var` (including `$keys` and `$mode`) and conditional `(...)` groups.
---@field editor jig.ui.TuiEditor? Editor borders. Defaults to activity and spinner on top, empty bottom. Strings expand `$var` and conditional `(...)` groups.
---@field window_title string Terminal window title template (OSC 2). Defaults to `"$title"`, falling back to the directory basename when empty. Empty disables title updates.
---@field syntax jig.ui.TuiSyntax Syntax highlighting grammar directories and token styles.
---@field keys jig.ui.TuiKeyBinding[] Key bindings, oldest first (newer bindings take precedence). Defaults are pre-populated.
---@field modes table<string, jig.ui.TuiMode> Named key modes keyed by mode name.
---@field jobs jig.ui.TuiJobs Background jobs strip options.
---@field key_hints integer Milliseconds before a pending key sequence shows a popup of next keys (`0` turns it off). Defaults to `500`.

---@class jig.ui.TuiMarks Gutter marks, each one cell wide. Each mark uses its kind's default color unless `role` is set. Only `running` animates a spinner.
---@field user jig.Span User prompt.
---@field assistant jig.Span Assistant reply.
---@field event jig.Span Session event.
---@field running jig.ui.TuiSpan Running tool call.
---@field done jig.Span Completed tool call.
---@field failed jig.Span Failed tool call.

---@class jig.ui.TuiEditor Editor borders.
---@field top jig.Segment[]?
---@field bottom jig.Segment[]?

---@class jig.ui.TuiCursor Editor cursor.
---@field style "block"|"beam"|"underline"
---@field blink boolean

---@class jig.ui.TuiSyntax Syntax highlighting options.
---@field grammars string[] Grammar directories searched before installed defaults. Empty uses `$XDG_DATA_HOME/jig/grammars` (or `~/.local/share/jig/grammars`).
---@field styles jig.ui.TuiSyntaxStyles Token styles by highlight category.

---@class jig.ui.TuiSyntaxStyles Token styles by highlight category.
---@field keyword jig.ui.TuiSyntaxStyle
---@field string jig.ui.TuiSyntaxStyle
---@field comment jig.ui.TuiSyntaxStyle
---@field number jig.ui.TuiSyntaxStyle
---@field type jig.ui.TuiSyntaxStyle
---@field function jig.ui.TuiSyntaxStyle
---@field operator jig.ui.TuiSyntaxStyle
---@field punctuation jig.ui.TuiSyntaxStyle

---@class jig.ui.TuiSyntaxStyle Terminal style for one syntax token category.
---@field fg integer|string? Palette color index `0` to `255` or `#rrggbb` hex string.
---@field bg integer|string? Palette color index `0` to `255` or `#rrggbb` hex string.
---@field bold boolean?
---@field italic boolean?
---@field dim boolean?

---@class jig.ui.TuiKeyBinding One key binding entry.
---@field key string Key or sequence spelling (such as `"ctrl+g"` or `"ctrl+s>t"`), optionally prefixed with `mode/`.
---@field action string? Action name (such as `"tui:quit"` or `"interrupt"`), or nil to block the key in its mode.
---@field args table? Optional arguments passed to the action.

---@class jig.ui.TuiMode Named key mode settings.
---@field exclusive boolean? When true, unbound keys do not fall through to outside bindings or the editor.

---@class jig.ui.TuiJobs Background jobs strip options.
---@field max_rows integer Maximum running job rows shown above the editor (`0` hides the strip). Defaults to `3`.

---@class jig.ui.TuiAttrs: jig.Attrs
---@field spinner? number Seconds from `0.05` to `60`. The TUI shows each line of the text as a frame, and a new frame every `spinner` seconds.

---@alias jig.ui.TuiSpan string|{ [1]: string, [2]: jig.ui.TuiAttrs? }
