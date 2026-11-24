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

Each UI declares its own options. When a UI attaches, `ui_attach` hooks receive `event = { name, options, defaults }` and change `event.options` in place:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  local options = event.options --[[@as jig.ui.TuiOptions]]
  options.cursor = { style = "block", blink = false }
  options.marks.user = { "›", { role = "accent", bold = true } }
  options.marks.running = jig.ui.spinner{ frames = { "⠋", "⠙", "⠹", "⠸" }, interval = 0.08 }
end)
```

Each hook sees changes made by earlier hooks. Unknown option keys emit a notice while keeping valid options. An invalid option value emits a notice and reverts all TUI options to their defaults.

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
| `footer` | `nil` | Rows below the editor. `nil` shows the directory, the usage, and the model. |
| `editor` | `nil` | Editor borders. `nil` shows active status and available action keys. |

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

Usually both are functions of `ctx`. `event.defaults.footer(ctx)` and `event.defaults.editor(ctx)` return the TUI's default values when the options are `nil`. Call them to extend the defaults:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  event.options.footer = function(ctx)
    local rows = event.defaults.footer(ctx)
    table.insert(rows, { "", string.format("%d tokens out", ctx.usage.output) })
    return rows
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
