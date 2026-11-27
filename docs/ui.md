# User interface

## Styled text

UI functions and options accept segments built from spans:

- A **span** is a plain string or `{ "text", attrs }`.
- A **segment** is a span or a list of spans: `{ span1, span2, ... }`.

```lua
-- Plain segment
"plain"

-- Segment of one styled span
{ "warning", { role = "warning", bold = true } }

-- Segment with multiple spans
{ "↑12k ", { "95%", { role = "error" } } }
```

Supported `attrs` fields:

| Field | Value |
| --- | --- |
| `role` | `"normal"`, `"muted"`, `"accent"`, `"added"`, `"removed"`, `"warning"`, `"error"`, or `"hint"`. The UI chooses colors for each role. |
| `bold` | `boolean` |
| `italic` | `boolean` |
| `prefix` | `boolean`. Marks text at the start of a line that is not content, such as a line number. Wrapped lines align after it. Mouse selection omits it. |
| `spinner` | `number` (`0.05` to `60`). Animates each line of the span text as a frame at this interval in seconds. Prefer `jig.ui.spinner()`. |

## Options

Each UI declares its own options. When a UI attaches, `ui_attach` hooks receive `event = { name, options }` and change `event.options` in place:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  local options = event.options --[[@as jig.ui.TuiOptions]]
  options.cursor = { style = "block", blink = false }
  options.marks.user = { "›", { role = "accent", bold = true } }
  options.marks.running = jig.ui.spinner{ frames = { "⠋", "⠙", "⠹", "⠸" }, interval = 0.08 }
end)
```

Each hook gets the changes made by earlier hooks. Unknown option keys emit a notice while keeping valid options. An invalid option value emits a notice and reverts all TUI options to their defaults.

`share/jig/types/tui.lua` declares the TUI options for the Lua language server:

| Option | Default | Description |
| --- | --- | --- |
| `marks.user`, `marks.assistant` | `▶` | Gutter mark for user prompts and assistant replies. |
| `marks.event` | `◆` | Gutter mark for session events. |
| `marks.running` | Spinner | Gutter mark for running tool calls. |
| `marks.done`, `marks.failed` | `✓`, `✗` | Gutter mark for completed or failed tool calls. |
| `cursor.style` | `"beam"` | Editor cursor shape: `"block"`, `"beam"`, or `"underline"`. |
| `cursor.blink` | `true` | Whether the editor cursor blinks. |
| `open_call_rows` | `20` | Maximum rows shown in an expanded tool call body (`0` shows all). |
| `footer` | Template rows | Rows below the editor. Defaults to directory, usage, and model. `nil` resets to the default. |
| `editor` | Template borders | Editor borders. Defaults to activity and action hints on top. `nil` resets to the default. |

Each mark is a span one cell wide and uses the default color for its kind unless `role` is set. Only `marks.running` animates a spinner.

### Values that change

Any option value can be a function. Jig calls it with `ctx` and sends its result to the UI in place of the function. A function can return a second value, `{ expires = unix_seconds }`. Jig then calls the function again at that time, with a minimum delay of 0.1 seconds.

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  event.options.cursor.blink = function(ctx) return ctx.activity ~= nil end
end)
```

`ctx` has these fields:

- `now`: Unix time in seconds (with fraction)
- `cwd`, `home` (`nil` if unknown), `session` (`nil` if unsaved)
- `model`: `"provider/name"`, or `""` when no model is usable
- `thinking`: current level, or `nil` for models without thinking
- `activity`: `{ text, progress? }` while active, or `nil` when idle
- `usage`: same structure as `jig.usage()`
- `actions`: flat list of currently available core and tool actions as `{ name, label, description?, key? }` entries (excludes extension actions and `trigger`)

Jig calls each function again when a field of `ctx` other than `now` changes. Do not depend on other state that changes. Jig sends the options again only when a value changes. Failed functions resolve to `nil` and emit a notice.

A later hook sees the function. Call it to extend its value.

## Footer and editor borders

The TUI's `footer` option is a list of rows, where each row is a list of segments. The TUI distributes segments evenly across the width (two segments align to the left and right edges).

The `editor` option is `{ top = segments, bottom = segments }`. The TUI fills each border with `─` and keeps one cell of `─` at each end. Include leading and trailing spaces in segment text.

### Templates

`footer` and `editor` start with plain template strings in `event.options`. The TUI expands them against the session state whenever it renders:

- `$name` or `${name}` inserts a variable value (or empty when absent).
- `${name|filter}` inserts the value through a filter:
  - `elapsed` shows a time in Unix milliseconds as the time since then, such as `5s`, `1m 05s` or `2h 01m`. The TUI updates it each second.
  - `tokens` shows a number as a short token count, such as `999`, `1.2k` or `12M`.
  - A value that is not a whole number, or an unknown filter, inserts nothing.
- `(...)` is a conditional group. If it contains at least one variable, it renders only when at least one variable inside it is non-empty. A parenthesized group with no variable inside, such as `(12s)`, stays literal.
- `\` escapes `$`, `(`, `)`, and `\`.
- A span's `role` attribute can also be a `$name` variable, such as `{ "($usage.context.percent%/$usage.context.window)", { role = "$usage.context.role" } }`.

Available template variables:

| Variable | Value |
| --- | --- |
| `$cwd` | Working directory with `~` for `$HOME`. |
| `$model` | Active model (`"provider/name"`). |
| `$thinking` | Active thinking level, or empty when unsupported. |
| `$usage.input`, `$usage.output`, `$usage.cache_read`, `$usage.cache_write` | Formatted session token counts, or empty when zero. |
| `$usage.cache_hit` | Integer cache hit percentage, or empty with no prompt tokens. |
| `$usage.cost` | Session USD cost (`"0.012"` or `"0.012+"` with unpriced turns), or empty when zero. |
| `$usage.context.tokens`, `$usage.context.window`, `$usage.context.percent` | Last turn's context size, window, and percentage. |
| `$usage.context.role` | `"normal"`, `"warning"` (>70%), or `"error"` (>90%). |
| `$activity.text`, `$activity.progress` | Current activity label and integer progress percentage. |
| `$run.started` | When the run started, in Unix milliseconds, or empty when idle. Use `${run.started\|elapsed}` to show how long the run takes. |
| `$spinner` | Default activity spinner while active, or empty when idle. |
| `$hints` | Keyed action hints joined by ` · `. |
| `$var.name` | The value of `name` in `jig.var`. |

`$var.name` inserts the text of a string, number or boolean. A segment inserts its styled spans. A value that is missing, nil or an empty string inserts nothing. The TUI does not expand templates in the value.

```lua
jig.var.branch = "main"
jig.var.checks = { "1 failing", { role = "warning" } }
jig.var.since = os.time() * 1000
```

The footer can then show `(${var.since|elapsed})`.

Edit `event.options.footer` or `event.options.editor` directly to extend the defaults:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  table.insert(event.options.footer[2], 2, { "(cache $usage.cache_hit%)", { role = "muted" } })
end)
```

Combine templates with a Lua function when you need timers or custom state:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  local activity = event.options.editor.top[1]
  event.options.editor.top[1] = function(ctx)
    if not ctx.activity then return activity end
    return activity .. "(busy) "
  end
end)
```

More examples:

- [examples/tui/footer.lua](../examples/tui/footer.lua) adds the cache hit rate to the footer.
- [examples/tui/editor.lua](../examples/tui/editor.lua) adds the run time to the editor's top border.

These functions help to make segments:

- `jig.ui.spinner(opts?)` returns an animated span that supports `..` concatenation with strings, spans, and segments. Pass `{ frames = { "◐", "◓", "◑", "◒" }, interval = 0.1 }` to customize frames and speed (`interval` from `0.05` to `60` seconds).
- `jig.ui.tokens(count)` formats a token count as the TUI does, such as `"1.2k"`.

## Dialogs

Built-in dialogs handle common user prompts:

```lua
jig.ui.select({ "small", "large" }, { title = "Size" }, function(_, value)
  if value then jig.notify("picked " .. value) end
end)

jig.ui.confirm("Delete the build directory?", function(_, yes)
  if yes then jig.notify("confirmed") end
end)

jig.ui.ask("Branch name", { value = "fix-" }, function(_, text)
  if text then jig.notify("branch " .. text) end
end)
```

- `jig.ui.select(items, opts?, fn?)`: each item is a string or `{ label, detail?, value? }`. `value` defaults to `label`. `opts` accepts `{ title?, selected? }`, and `selected` starts at 1. `opts` may be omitted (`jig.ui.select(items, fn)`). Typing filters items. `fn(ctx, value)` receives the selected item's value, or `nil` on cancel.
- `jig.ui.confirm(text, fn?)`: starts with `No` selected. `fn(ctx, yes)` receives `true` for yes, or `false` for no or cancel. If `fn` is omitted, selecting `No` returns `"the user said no"`.
- `jig.ui.ask(prompt, opts?, fn?)`: `opts` accepts `{ value?, placeholder? }`. `opts` may be omitted (`jig.ui.ask(prompt, fn)`). `fn(ctx, text)` receives the entered text, or `nil` on cancel.

Each UI shows a dialog in its own way. In the TUI, the arrow keys, `tab`, `shift+tab`, `ctrl+p`, and `ctrl+n` move in a list, and `enter` answers. In a confirm dialog, `y` and `n` answer too. Pressing `esc` or `ctrl+c` cancels a dialog. With no attached UI, dialogs cancel immediately.

Each function returns a handle. `handle:close()` closes the dialog without an answer.

A `tool_call` hook may return a dialog handle. The tool call waits for the response. The callback's return value becomes the hook's result. A cancelled dialog blocks the call. See [Hooks](tools-and-hooks.md#hooks).
