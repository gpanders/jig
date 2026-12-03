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

`jig.ui.dialog(questions, fn?)` asks the user one question or several. Each question has a list of options:

```lua
jig.ui.dialog({ header = "Size", options = { "small", "large" } }, function(_, value)
  if value then jig.notify("picked " .. value) end
end)

jig.ui.dialog({ text = "Delete the build directory?", options = { "Yes", "No" }, selected = 2 }, function(_, choice)
  if choice == "Yes" then jig.notify("confirmed") end
end)

jig.ui.dialog({ header = "Branch name", options = { { label = "Branch", input = { value = "fix-" } } } }, function(_, text)
  if text then jig.notify("branch " .. text) end
end)
```

A question is a table with these fields:

- `options`: a list. Each option is a string or `{ label, detail?, value?, input? }`. `value` defaults to `label`.
- `input`: `true` or `{ value?, placeholder? }`. The user types the answer to this option.
- `header`: a short name for the question.
- `text`: what the question asks, as a string or styled spans.
- `multiple`: when `true`, the user can choose more than one option.
- `selected`: the option, or the list of options, chosen at first. It counts from 1.

`fn(ctx, answer)` receives the answer, or `nil` on cancel:

- The answer to a question is the value of the chosen option, or the text that the user typed for an option with `input`.
- When `multiple` is set, the answer is a list of those values.
- Pass a list of questions to ask them together. The answer is then a list with the answer to each question.

```lua
jig.ui.dialog({
  { header = "Color", options = { "red", "blue", { label = "Other", input = true } } },
  { header = "Size", options = { "S", "M", "L" }, multiple = true },
}, function(_, answers)
  if answers then jig.notify(answers[1] .. ": " .. table.concat(answers[2], ", ")) end
end)
```

Each UI shows a dialog in its own way. A dialog stays open while no UI is attached. A UI that attaches shows it.

`jig.ui.dialog` returns a handle:

- `handle:close()` closes the dialog without an answer.
- `handle:wait()` waits for the user and returns the value that `fn` receives. It returns `nil` if the dialog is cancelled or closed. A tool's `execute` function can wait. A stop of the run stops the wait and closes the dialog.

[examples/tools/question.lua](../examples/tools/question.lua) is a tool that asks the user questions and waits for the answers.

A `tool_call` hook may return a dialog handle. The tool call waits for the response. The callback's return value becomes the hook's result. Without a callback, any answer lets the call run. A cancelled dialog blocks the call. See [Hooks](tools-and-hooks.md#hooks).
