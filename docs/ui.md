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
| `prefix` | `boolean`. Marks text at the start of a line that is not content, such as a line number. Wrapped lines align after it. Selection omits it. |

## Options

Each UI declares its own options. When a UI attaches, `ui_attach` hooks receive `event = { name, options }` and change `event.options` in place:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  event.options.thinking = "collapsed"
end)
```

Each hook gets the changes made by earlier hooks. Options are data. A function in `event.options` fails the `ui_attach` hook. To expose dynamic values to a UI, publish them with `jig.var`.

For UI-specific options:

- **Terminal UI (`"tui"`):** see [Terminal UI](tui.md).
- **Web UI (`"web"`):** supports `thinking`, `tools`, `divider`, and `timestamps` with the same values and defaults as the TUI. An invalid value emits a notice and keeps that option's default. Its header buttons cycle `thinking` and `tools` and toggle `timestamps` until the UI attaches again. In a long session, the web UI first shows the newest messages and adds older ones as you scroll up. The browser's find command searches only the messages already shown.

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

Each UI shows a dialog in its own way. A dialog stays open while no UI is attached. A UI that attaches shows it.

Each function returns a handle:

- `handle:close()` closes the dialog without an answer.
- `handle:wait()` waits for the user and returns the value that `fn` receives. It returns `nil` if the dialog is cancelled or closed. A tool's `execute` function can wait. A stop of the run stops the wait and closes the dialog.

A `tool_call` hook may return a dialog handle. The tool call waits for the response. The callback's return value becomes the hook's result. A cancelled dialog blocks the call. See [Hooks](tools-and-hooks.md#hooks).
