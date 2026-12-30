---@meta
-- TUI options modified by `ui_attach` hooks. `zig build` installs this file
-- next to `jig.lua`.

---@class jig.ui.TuiOptions
---@field marks jig.ui.TuiMarks
---@field cursor jig.ui.TuiCursor
---@field open_call_rows integer Maximum rows shown in an expanded tool call body (`0` shows all).
---@field thinking "hidden"|"collapsed"|"expanded" How thinking blocks show when the UI attaches. Defaults to `"hidden"`.
---@field tool_presentation "icon"|"name"|"both"|"neither" How individual calls show icons and names. Defaults to "icon".
---@field tools "coalesced"|"collapsed"|"expanded" How tool calls show when the UI attaches. Defaults to `"coalesced"`.
---@field tool_group_min integer Minimum consecutive completed tool calls collapsed into a group when `tools` is `"coalesced"` (at least `2`). Defaults to `4`.
---@field divider integer Seconds. A prompt that comes more than this long after the latest time above it has a rule with its time. `0` shows no rules. Defaults to `900`.
---@field timestamps boolean Whether each prompt, reply and tool call shows its time at the right edge. Defaults to `false`.
---@field footer jig.Segment[][]? Rows below the editor. Defaults to empty. Strings expand `$var` (including `$keys` and `$mode`) and conditional `(...)` groups.
---@field editor jig.ui.TuiEditor? Editor borders. Defaults to activity and spinner on top, empty bottom. Strings expand `$var` and conditional `(...)` groups.
---@field window_title string Terminal window title template (OSC 2). Defaults to `"$title"`, falling back to the directory basename when empty. Empty disables title updates.
---@field syntax jig.ui.TuiSyntax Syntax highlighting grammar directories.
---@field theme jig.ui.TuiTheme Colors and styles for roles, syntax tokens, markdown, and UI chrome.
---@field icons false|table<string, string|false> Named vector icon SVG or path `d` overrides. Set an entry to `false` to disable one icon, or set `icons = false` to disable all icons.
---@field keys jig.ui.TuiKeyBinding[] Key bindings, oldest first (newer bindings take precedence). Defaults are pre-populated.
---@field modes table<string, jig.ui.TuiMode> Named key modes keyed by mode name.
---@field jobs jig.ui.TuiJobs Background jobs strip options.
---@field key_hints integer Milliseconds before a pending key sequence shows a popup of next keys (`0` turns it off). Defaults to `500`.

---@alias jig.ui.TuiMark jig.Span|{ icon?: string|false, text?: string, role?: string, bold?: boolean, italic?: boolean }

---@class jig.ui.TuiMarks Gutter marks, each one cell wide. Each mark uses its kind's default color unless `role` is set. `pending`, `running`, and `background` animate when `spinner`, `pulse`, or `rotate` is set.
---@field user jig.ui.TuiMark User prompt.
---@field assistant jig.ui.TuiMark Assistant reply.
---@field aside jig.ui.TuiMark Posted aside outside the user/assistant conversation.
---@field pending jig.ui.TuiSpan Pending or argument-streaming tool call.
---@field running jig.ui.TuiSpan Running tool call.
---@field background jig.ui.TuiSpan Running background job in the transcript or jobs strip.
---@field done jig.ui.TuiMark Completed tool call.
---@field failed jig.ui.TuiMark Failed tool call.
---@field focus jig.ui.TuiMark Focused transcript item indicator.

---@class jig.ui.TuiEditor Editor borders.
---@field top jig.Segment[]?
---@field bottom jig.Segment[]?

---@class jig.ui.TuiCursor Editor cursor.
---@field style "block"|"beam"|"underline"
---@field blink boolean

---@class jig.ui.TuiSyntax Syntax highlighting options.
---@field grammars string[] Grammar directories searched before installed defaults. Empty uses `$XDG_DATA_HOME/jig/grammars` (or `~/.local/share/jig/grammars`).

---@class jig.ui.TuiTheme Grouped theme overrides. Omitted `markdown` and `ui` slots derive from `roles`.
---@field roles jig.ui.TuiThemeRoles? Semantic role styles (`normal` also sets the canvas foreground and background).
---@field syntax jig.ui.TuiThemeSyntax? Syntax highlighting token styles.
---@field markdown jig.ui.TuiThemeMarkdown? Rendered Markdown styles.
---@field ui jig.ui.TuiThemeUi? Transcript and UI chrome styles.
---@field modes table<string, jig.ui.TuiStyle>? The prompt's border while a key mode is active, by mode name.

---@class jig.ui.TuiThemeRoles Semantic role style overrides.
---@field normal jig.ui.TuiStyle?
---@field muted jig.ui.TuiStyle?
---@field accent jig.ui.TuiStyle?
---@field added jig.ui.TuiStyle?
---@field removed jig.ui.TuiStyle?
---@field warning jig.ui.TuiStyle?
---@field error jig.ui.TuiStyle?
---@field hint jig.ui.TuiStyle?

---@class jig.ui.TuiThemeSyntax Syntax token style overrides.
---@field keyword jig.ui.TuiStyle?
---@field string jig.ui.TuiStyle?
---@field comment jig.ui.TuiStyle?
---@field number jig.ui.TuiStyle?
---@field type jig.ui.TuiStyle?
---@field function jig.ui.TuiStyle?
---@field operator jig.ui.TuiStyle?
---@field punctuation jig.ui.TuiStyle?

---@class jig.ui.TuiThemeMarkdown Markdown style overrides.
---@field heading jig.ui.TuiStyle?
---@field code jig.ui.TuiStyle?
---@field code_block jig.ui.TuiStyle?
---@field link jig.ui.TuiStyle?
---@field emphasis jig.ui.TuiStyle?
---@field strong jig.ui.TuiStyle?
---@field strike jig.ui.TuiStyle?

---@class jig.ui.TuiThemeUi Transcript and UI chrome style overrides.
---@field user jig.ui.TuiStyle?
---@field user_mark jig.ui.TuiStyle?
---@field reference jig.ui.TuiStyle?
---@field reference_unavailable jig.ui.TuiStyle?
---@field agent_marks jig.ui.TuiStyle[]? Rotating gutter and sender styles for agent-sent messages.
---@field assistant_mark jig.ui.TuiStyle?
---@field thinking jig.ui.TuiStyle?
---@field caption jig.ui.TuiStyle?
---@field queued jig.ui.TuiStyle?
---@field decoration jig.ui.TuiStyle?
---@field running jig.ui.TuiStyle?
---@field done jig.ui.TuiStyle?
---@field failed jig.ui.TuiStyle?
---@field tool_running jig.ui.TuiStyle?
---@field tool_running_name jig.ui.TuiStyle?
---@field tool_running_icon jig.ui.TuiStyle?
---@field tool_done jig.ui.TuiStyle?
---@field tool_done_name jig.ui.TuiStyle?
---@field tool_done_icon jig.ui.TuiStyle?
---@field tool_failed jig.ui.TuiStyle?
---@field tool_failed_name jig.ui.TuiStyle?
---@field tool_failed_icon jig.ui.TuiStyle?
---@field tool_group jig.ui.TuiStyle?
---@field tool_group_running jig.ui.TuiStyle?
---@field tool_group_failed jig.ui.TuiStyle?
---@field aside jig.ui.TuiStyle?
---@field notice_error jig.ui.TuiStyle?
---@field notice_warning jig.ui.TuiStyle?
---@field notice_info jig.ui.TuiStyle?
---@field border jig.ui.TuiStyle?
---@field editor_border jig.ui.TuiStyle?
---@field editor_border_unfocused jig.ui.TuiStyle?
---@field spinner jig.ui.TuiStyle?
---@field footer jig.ui.TuiStyle?
---@field tab_bar jig.ui.TuiStyle?
---@field tab_active jig.ui.TuiStyle?
---@field tab_inactive jig.ui.TuiStyle?
---@field tab_accent jig.ui.TuiStyle?
---@field scrollbar jig.ui.TuiStyle?
---@field scrollbar_drag jig.ui.TuiStyle?
---@field focus jig.ui.TuiStyle?
---@field selection jig.ui.TuiStyle?
---@field selected jig.ui.TuiStyle?
---@field match jig.ui.TuiStyle?
---@field search_match jig.ui.TuiStyle? Matches of a transcript search.
---@field search_current jig.ui.TuiStyle? The current match of a transcript search.

---@alias jig.ui.TuiColor integer|string Palette index `0` to `255`, `#rrggbb` hex string, or `"default"`.

---@alias jig.ui.TuiStyle jig.ui.TuiColor|jig.ui.TuiStyleTable Shorthand foreground color or full style table.

---@class jig.ui.TuiStyleTable Terminal style attributes for one theme slot.
---@field fg jig.ui.TuiColor?
---@field bg jig.ui.TuiColor?
---@field bold boolean?
---@field italic boolean?
---@field dim boolean?
---@field underline boolean?
---@field strikethrough boolean?
---@field reverse boolean?

---@class jig.ui.TuiKeyBinding One key binding entry.
---@field key string Key or sequence spelling (such as `"ctrl+g"` or `"ctrl+s>t"`), optionally prefixed with `mode/`.
---@field action string? Action name (such as `"tui.quit"` or `"interrupt"`), or nil to block the key in its mode.
---@field args table? Optional arguments passed to the action.

---@class jig.ui.TuiMode Named key mode settings.
---@field exclusive boolean? When true, unbound keys do not fall through to outside bindings or the editor.

---@class jig.ui.TuiJobs Background jobs strip options.
---@field max_rows integer Running job rows shown directly above the editor before collapsing into one expandable summary row (`0` hides the strip). Defaults to `1`.

---@class jig.ui.TuiAttrs: jig.Attrs
---@field spinner? number Seconds from `0.05` to `60`. The TUI shows each line of the text as a frame, and a new frame every `spinner` seconds. Mutually exclusive with `pulse` and `rotate`.
---@field pulse? number Seconds from `0.2` to `60`. The TUI modulates the span's color across a breathing cycle of `pulse` seconds. Mutually exclusive with `spinner` and `rotate`.
---@field rotate? number Seconds from `0.5` to `60`. The TUI rotates a supported vector icon (such as `◌`) through one full turn every `rotate` seconds. Mutually exclusive with `spinner` and `pulse`.

---@alias jig.ui.TuiSpan string|{ [1]: string, [2]: jig.ui.TuiAttrs? }
