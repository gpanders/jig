# User interface

## Styled text

UI functions accept segments built from spans:

- A **span** is a plain string or `{ "text", attrs }`.
- A **segment** is a plain string or a list of spans: `{ span1, span2, ... }`.

```lua
-- Plain segment
"plain"

-- Single styled span wrapped as a segment
{ { "warning", { role = "warning", bold = true } } }

-- Segment with multiple spans
{ "↑12k ", { "95%", { role = "error" } } }
```

Footer and editor rows expect segments, so wrap a single styled span in an outer table.

Supported `attrs` fields:

| Field | Value |
| --- | --- |
| `role` | `"normal"`, `"muted"`, `"accent"`, `"added"`, `"removed"`, `"warning"`, `"error"`, or `"hint"`. The UI chooses colors for each role. |
| `bold` | `boolean` |
| `italic` | `boolean` |
| `gutter` | `boolean`. Marks non-content text at the start of a line (such as a line number). Wrapped lines align after it, and mouse selection omits it. |
| `spinner` | `number` (`0.05` to `60`). Animates each line of the span text as a frame at this interval in seconds. Prefer `jig.ui.spinner()`. |

## Options

Each UI declares its own options. When a UI attaches, `ui_attach` hooks receive `ui = { name, options, actions }` and mutate `ui.options` in place:

```lua
jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  local options = ui.options --[[@as jig.ui.TuiOptions]]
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
| `group_tool_calls` | `true` | Whether consecutive tool calls in one reply share a single row. |
| `open_call_rows` | `20` | The most rows that the open body of a tool call shows. `0` shows all. |

Each mark is a span one cell wide and uses the default color for its kind unless `role` is set. Only `marks.running` animates a spinner.

## Footer

`jig.ui.footer(ctx)` returns a list of rows, where each row is a list of segments. The UI distributes segments evenly across the width (two segments align to the left and right edges).

Assign a new function to `jig.ui.footer` to customize it. Call the previous function to extend the default footer:

```lua
local footer = jig.ui.footer
function jig.ui.footer(ctx)
  local rows = footer(ctx)
  table.insert(rows, { "", string.format("%d tokens out", ctx.usage.output) })
  return rows
end
```

## Editor borders

`jig.ui.editor(ctx)` returns `{ top = segments, bottom = segments }`. The terminal fills each border with `─` and keeps one cell of `─` at each end. Include leading and trailing spaces in segment text.

```lua
local editor = jig.ui.editor
function jig.ui.editor(ctx)
  local borders = editor(ctx)
  if ctx.activity then
    borders.top[1] = " " .. jig.ui.spinner() .. " Busy "
  end
  borders.bottom = { "", " " .. ctx.model .. " " }
  return borders
end
```

`jig.ui.spinner(opts?)` returns an animated span that supports `..` concatenation with strings, spans, and segments. Pass `{ frames = { "◐", "◓", "◑", "◒" }, interval = 0.1 }` to customize frames and speed (`interval` from `0.05` to `60` seconds).

### Widget context and refresh

Both `jig.ui.footer` and `jig.ui.editor` receive `ctx` with:

- `now`: Unix time in seconds (with fraction)
- `cwd`, `home` (`nil` if unknown), `session` (`nil` if unsaved)
- `model`: `"provider/name"`, or `""` when no model is usable
- `thinking`: current level, or `nil` for models without thinking
- `activity`: `{ text, progress? }` while active, or `nil` when idle
- `usage`: same structure as `jig.usage()`
- `actions`: flat list of currently available `{ name, label, key? }` entries (without `trigger`)

Jig re-evaluates footer and editor functions whenever any field of `ctx` other than `now` changes. Do not depend on external mutable state. To refresh on a timer, return `{ expires = unix_seconds }` as a second value. Jig calls the function again at that time, with a minimum delay of 0.1 seconds. See `examples/timer.lua`.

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

- `jig.ui.select(items, opts?, fn?)`: `opts` accepts `{ title?, selected? }`. `opts` may be omitted (`jig.ui.select(items, fn)`). Typing filters items. `fn(ctx, value)` receives the selected item's value, or `nil` on cancel.
- `jig.ui.confirm(text, fn?)`: starts with `No` selected. `fn(ctx, yes)` receives `true` for yes, or `false` for no or cancel. If `fn` is omitted, selecting `No` returns `"the user said no"`.
- `jig.ui.ask(prompt, opts?, fn?)`: `opts` accepts `{ value?, placeholder? }`. `opts` may be omitted (`jig.ui.ask(prompt, fn)`). `fn(ctx, text)` receives the entered text, or `nil` on cancel.

Pressing `esc` or `ctrl+c` cancels a dialog. With no attached UI, dialogs cancel immediately.

A `tool_call` hook may return a dialog handle. The tool call waits for the response, and the callback's return value becomes the hook's result. A cancelled dialog blocks the call. See [Hooks](tools-and-hooks.md#hooks).

## Custom overlays

Build custom dialogs with `jig.ui.open(tree, opts?)`:

```lua
local overlay = jig.ui.open(
  jig.ui.box{
    title = "Deploy",
    jig.ui.column{
      "Pick a target and enter a note.",
      jig.ui.list{
        items = {
          "staging",
          { label = "production", detail = "careful", value = "prod" },
        },
        filter = true,
      },
      jig.ui.field{ placeholder = "note" },
    },
  },
  {
    place = "center",
    width = "60%",
    on = function(_, event)
      if event.kind == "submit" then
        jig.notify(tostring(event.value))
        event.overlay:close()
      end
    end,
  }
)
```

### Widgets

- `jig.ui.list{ items, filter?, selected? }`: selectable list. Each item is a string or `{ label, detail?, value? }` (`value` defaults to `label`). `filter = true` filters by substring as the user types. `selected` is 1-based.
- `jig.ui.field{ value?, placeholder? }`: single-line text input.
- `jig.ui.column{ ... }`: stacks children vertically.
- `jig.ui.row{ ... }`: places children side by side with equal width.
- `jig.ui.box{ title?, child }`: draws a border and optional title around exactly one child.
- Any other child (string, span, or segment) renders as wrapped text.

### Overlay options, events, and methods

Options in `opts`:

- `place`: `"center"` (default), `"top"`, or `"bottom"`.
- `width`: integer cell count or percentage string (default: `"60%"`).
- `height`: integer cell count or percentage string (default: fits content).
- `on(ctx, event)`: receives `{ kind = "submit" | "cancel", overlay, widget?, value? }`.

Keyboard navigation inside overlays:

- `tab` and `shift+tab`: switch focus between lists and fields.
- Arrow keys, `ctrl+p`, and `ctrl+n`: move within a list.
- `enter`: submit the active widget.
- `esc` and `ctrl+c`: send `cancel` and close the overlay.

Overlay handle methods:

- `overlay:update(tree, opts?)`: replaces the widget tree while preserving state of matching widgets in the same positions. Omitting `opts` resets `place`, `width`, and `height` to their defaults.
- `overlay:close()`: closes the overlay.
