# The UI

## Text with a look

A segment is a string, or a list of spans. A span is a string, or `{ "text", attrs }`:

```lua
"plain"
{ "warning", { role = "warning", bold = true } }
{ "↑12k ", { "95%", { role = "error" } } }
```

Roles: `normal`, `muted`, `accent`, `added`, `removed`, `warning`, `error`, and `hint` for a key and the action it runs. The UI picks the colors.

`gutter = true` marks text at the start of a line that is not part of it, such as a line number in a tool's output: `{ " 12 ", { role = "muted", gutter = true } }`. The rest of the line wraps after it, and a selection with the mouse leaves it out.

## Options

Each UI has options of its own. When a UI attaches, `ui_attach` hooks get its name and its options, and change them in place:

```lua
jig.on("ui_attach", function(_, ui)
  if ui.name ~= "tui" then return end
  local options = ui.options --[[@as jig.ui.TuiOptions]]
  options.cursor = { style = "block", blink = false }
  options.marks.user = { "›", { role = "accent", bold = true } }
  options.marks.running = jig.ui.spinner{ frames = { "⠋", "⠙", "⠹", "⠸" }, interval = 0.08 }
end)
```

Each hook sees what the hooks before it changed. An option that the UI does not have gives a notice. So does a value that the UI cannot use, and then the UI keeps all its defaults.

The TUI has these options. `share/jig/types/tui.lua` describes them for the Lua language server.

| Option | Default | |
| --- | --- | --- |
| `marks.user`, `marks.assistant` | `▶` | A prompt and a reply |
| `marks.event` | `◆` | Something that happened, which the model hears |
| `marks.running` | a spinner | A tool call that runs |
| `marks.done`, `marks.failed` | `✓`, `✗` | A tool call that ended or failed |
| `cursor.style` | `"beam"` | `"block"`, `"beam"` or `"underline"` |
| `cursor.blink` | `true` | |
| `groups.enabled` | `true` | Whether the tool calls of one reply share a row |
| `groups.mixed` | `true` | Whether calls of different tools share a row |
| `groups.format` | nil | The text of the row |

A mark is a span one cell wide. It has the color of its kind unless it gives a role.

In `groups.format`, `{tools}` is each tool with its count, such as `read ×2 · bash`, `{calls}` the first line of each call, and `{count}` how many calls there are. Without it, a row shows `{tools}`, then `{calls}` when every call is of one tool. For example, `options.groups = { mixed = false, format = "{count} calls: {calls}" }`.

## The footer

`jig.ui.footer(ctx)` returns rows, and each row is a list of segments. The UI spreads a row's segments over the width: two segments sit at the left and the right edge.

```lua
local footer = jig.ui.footer
function jig.ui.footer(ctx)
  local rows = footer(ctx)
  table.insert(rows, { "", string.format("%d tokens out", ctx.usage.output) })
  return rows
end
```

`ctx` has `model`, `thinking`, `cwd`, `home` (nil when unknown), `activity` (what the core does, such as `{ text = "Working" }`; nil when idle), `usage` (as `jig.usage()` gives), `actions` (as `jig.actions` has them) and `now` (Unix time in seconds, with a fraction). jig calls the function when one of the others changes, so it must not depend on anything else.

A widget that shows the time returns a second value, `{ expires = time }`, with a time such as `ctx.now + 1`. jig calls it again then, after 0.1 s at the soonest. `examples/timer.lua` shows how long the run has gone on that way.

## The editor borders

`jig.ui.editor(ctx)` returns `{ top = segments, bottom = segments }`. The UI fills each border with `─`. Text brings its own spaces.

```lua
local editor = jig.ui.editor
function jig.ui.editor(ctx)
  local borders = editor(ctx)
  if ctx.activity then borders.top[1] = " " .. jig.ui.spinner() .. " Busy " end
  borders.bottom = { "", " " .. ctx.model .. " " }
  return borders
end
```

`jig.ui.spinner()` is a span that the UI animates. `..` joins it with text. `jig.ui.spinner{ frames = { "◐", "◓", "◑", "◒" }, interval = 0.1 }` shows other frames at another speed.

## Dialogs

```lua
jig.ui.select({ "small", "large" }, { title = "Size" }, function(_, value)
  if value then jig.notify("picked " .. value) end
end)

jig.ui.confirm("Delete the build folder?", function(_, yes) end)

jig.ui.ask("Branch name", { value = "fix-" }, function(_, text) end)
```

Esc cancels a dialog, and the function gets nil (`false` for `confirm`). With no UI, a dialog is cancelled at once.

A `tool_call` hook can return a dialog. The call waits for the answer, and what the function returns is the hook's answer. A cancelled dialog blocks the call. See [Tools and hooks](tools-and-hooks.md).

## Your own overlay

```lua
local overlay = jig.ui.open(
  jig.ui.box{ title = "Deploy",
    jig.ui.column{
      "Pick a target and a note.",
      jig.ui.list{ items = { "staging", { label = "production", detail = "careful", value = "prod" } }, filter = true },
      jig.ui.field{ placeholder = "note" },
    },
  },
  {
    place = "center",   -- or "top", "bottom"
    width = "60%",      -- or a number of cells
    on = function(_, event)
      if event.kind == "submit" then
        jig.notify(tostring(event.value))   -- the item's value, or the field's text
        event.overlay:close()
      end
    end,
  }
)
```

Widgets: `list` (pick an item; `filter = true` filters as you type), `field` (one line of text), `column`, `row`, `box`. Any other child is text. Tab moves between a list and a field.

`on` gets `{ kind = "submit" or "cancel", value, widget, overlay }`. Esc sends `cancel` and closes the overlay. `overlay:update(tree)` changes what it shows; `overlay:close()` closes it.
