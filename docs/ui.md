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

## Options

Each UI declares its own options. When a UI attaches, `ui_attach` hooks receive `event = { name, options }` and change `event.options` in place:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  local options = event.options --[[@as jig.ui.TuiOptions]]
  options.cursor = { style = "block", blink = false }
  options.marks.user = { "›", { role = "accent", bold = true } }
  options.marks.running = { "⠋\n⠙\n⠹\n⠸", { spinner = 0.08 } }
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
| `thinking` | `"hidden"` | How thinking blocks show: `"hidden"`, `"collapsed"` to one label each, or `"expanded"` in full. `tui:cycle_thinking` changes it until the option changes. |
| `tools` | `"coalesced"` | How tool calls show: `"coalesced"` shows the calls between two replies as one row, `"collapsed"` shows one row for each call, and `"expanded"` opens every call. `tui:cycle_tools` changes it until the option changes. |
| `divider` | `900` | Seconds. A prompt that comes more than this long after the latest time above it has a dim rule with its local time, and the date when the day changed. `0` shows no rules. |
| `timestamps` | `false` | Whether each prompt, reply and tool call shows its local time at the right edge of its first row. A group of calls shows its first call's time. `tui:toggle_timestamps` changes it until the option changes. |
| `footer` | Template rows | Rows below the editor. Defaults to directory, usage, and model. `nil` resets to the default. |
| `editor` | Template borders | Editor borders. Defaults to activity and action hints on top. `nil` resets to the default. |
| `syntax.grammars` | `{}` | List of grammar directories searched before installed defaults. An empty list searches `$XDG_DATA_HOME/jig/grammars` (or `~/.local/share/jig/grammars`) first. |
| `syntax.styles` | 16-color defaults | Table of `{ fg?, bg?, bold?, italic?, dim? }` styles keyed by `keyword`, `string`, `comment`, `number`, `type`, `function`, `operator`, and `punctuation`. `fg` and `bg` accept a `0` to `255` color index or `#rrggbb` hex string. |

Each mark is a span one cell wide and uses the default color for its kind unless `role` is set. Only `marks.running` animates a spinner.

A span in the TUI options can also set `spinner`, a number of seconds from `0.05` to `60`. The TUI then shows each line of the span text as a frame, and a new frame every `spinner` seconds.

### Web UI options

The web UI in `web/` attaches with the name `"web"`. Its options `thinking`, `tools`, `divider` and `timestamps` take the same values and defaults as the TUI options of the same names. An invalid value emits a notice in the web UI and keeps that option's default.

The web UI's header has a control for each display. The Thinking and Tools buttons cycle `thinking` and `tools`, and the Times button toggles `timestamps`, until the UI attaches again.

### Values that change

Options are data. A function in the options fails the `ui_attach` hook. To show a value that changes, use a template in `footer` or `editor`, such as `${run.started|elapsed}` (see [Templates](#templates)). To show a custom value, publish it with `jig.var` and insert it with `$var.name`.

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

More examples:

- [examples/tui/footer.lua](../examples/tui/footer.lua) adds the cache hit rate to the footer.
- [examples/tui/editor.lua](../examples/tui/editor.lua) adds the run time to the editor's top border.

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

Each UI shows a dialog in its own way. In the TUI, the arrow keys, `tab`, `shift+tab`, `ctrl+p`, and `ctrl+n` move in a list, and `enter` answers. In a confirm dialog, `y` and `n` answer too. Pressing `esc` or `ctrl+c` cancels a dialog. A dialog stays open while no UI is attached. A UI that attaches shows it.

Each function returns a handle. `handle:close()` closes the dialog without an answer.

A `tool_call` hook may return a dialog handle. The tool call waits for the response. The callback's return value becomes the hook's result. A cancelled dialog blocks the call. See [Hooks](tools-and-hooks.md#hooks).

## Syntax highlighting

The TUI highlights `read`, `write`, `edit`, `bash`, and `lua` tool bodies (plus code parts from Lua tools) using tree-sitter grammars loaded dynamically at run time.

Installed builds ship default grammars for `bash`, `json`, `javascript`, `lua`, and `zig` under `share/jig/grammars/` next to the `jig` binary. Each language lives in `<dir>/<language>/` with two files:

- `parser.dylib` on macOS or `parser.so` on Linux (exporting `tree_sitter_<language>`)
- `highlights.scm` (tree-sitter highlight queries)

### Adding or overriding grammars

By default, the TUI checks `$XDG_DATA_HOME/jig/grammars` (or `~/.local/share/jig/grammars`) before the installed `share/jig/grammars` directory. The first matching directory wins. To search additional directories, set `event.options.syntax.grammars` in a `ui_attach` hook:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  event.options.syntax.grammars = { "~/grammars", "/opt/tree-sitter-grammars" }
  event.options.syntax.styles.keyword = { fg = 5, bold = true }
end)
```

To build a grammar from its upstream repository (for example `tree-sitter-rust` or `tree-sitter-python`):

```sh
mkdir -p ~/.local/share/jig/grammars/rust
zig cc -O2 -shared -I src src/parser.c src/scanner.c -o ~/.local/share/jig/grammars/rust/parser.dylib
codesign -s - ~/.local/share/jig/grammars/rust/parser.dylib  # macOS only
cp queries/highlights.scm ~/.local/share/jig/grammars/rust/highlights.scm
```

Omit `src/scanner.c` if the grammar has no external scanner. On Linux, name the shared library `parser.so` and skip `codesign`.

Compiled parsers from Neovim work directly. Neovim's query files often use `#lua-match?`. Patterns with unsupported predicates are skipped while the rest of the query still runs.

The grammar folder has no default sandbox write restriction, so agents can install grammars there. To keep the folder read-only for sandboxed commands, add a deny rule for it in your [sandbox configuration](sandbox.md).
