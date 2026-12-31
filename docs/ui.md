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

Each UI declares its own options. When a UI attaches, `ui_attach` hooks receive `event = { name, accept, options }` and change `event.options` in place (see [`ui_attach`](tools-and-hooks.md#ui_attach)):

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  event.options.thinking = "collapsed"
end)
```

Each hook gets the changes made by earlier hooks. Options are data. A function in `event.options` fails the `ui_attach` hook. To expose dynamic values to a UI, publish them with `jig.vars.set` (passing `{ agent = id }` for one agent). Pass `{ persist = true }` to save a variable so it survives restarts. Session listings include persisted session variables.

For UI-specific options:

- **Terminal UI (`"tui"`):** see [Terminal UI](tui.md).
- **Web UI (`"web"`):** see [Web UI options](web.md#options).

In both UIs, incoming agent messages start collapsed. Select "From agent N" to show the full message. Use the adjacent arrow to open the sender. The web UI keeps an expanded message open if it remains in the transcript after reconnecting.

Both UIs support `tool_presentation` independently of [tool grouping](tui.md#transcript).

- `"icon"` (default) replaces the standalone tool name or namespace with the tool icon. For example, `job.output` shows the clock icon followed by `output`. If the UI cannot display the icon, it shows the full name.
- `"name"` shows the full name.
- `"both"` shows the icon and full name.
- `"neither"` hides both.

A tool's explicit icon overrides the namespace default. To see the full name, open the call in the TUI, or hover over it in the web UI.

## Dialogs

`jig.ui.dialog { items, activity?, execute? }` asks the user one question or several:

- `items`: the list of questions.
- `activity`: what the asking agent shows while it waits, such as `"Waiting for review"`. The default is `"Waiting for input"`.
- `execute(ctx, answer)`: receives the answer, or `nil` on cancel.

```lua
jig.ui.dialog {
  items = { { header = "Size", options = { "small", "large" } } },
  execute = function(_, answer)
    if answer then jig.notify("picked " .. answer[1]) end
  end,
}

jig.ui.dialog {
  items = { { text = "Delete the build directory?", options = { "Yes", "No" }, selected = 2 } },
  activity = "Waiting for confirmation",
  execute = function(_, answer)
    if answer and answer[1] == "Yes" then jig.notify("confirmed") end
  end,
}
```

A question is a table with these fields:

- `options`: a list. Each option is a string or `{ label, description?, value?, input? }`. `value` defaults to `label`. Use `description` for secondary text. For example, change `{ label = "Fast", detail = "Short run" }` to `{ label = "Fast", description = "Short run" }`.
- `input`: `true` or `{ value?, placeholder? }`. The user types the answer to this option.
- `header`: a short name for the question.
- `text`: what the question asks, as a string or styled spans.
- `multiple`: when `true`, the user can choose more than one option.
- `selected`: the option, or the list of options, chosen at first. It counts from 1.

The answer is a list with the answer to each question:

- The answer to a question is the value of the chosen option, or the text that the user typed for an option with `input`.
- When `multiple` is set, the answer to the question is a list of those values.

```lua
jig.ui.dialog {
  items = {
    { header = "Color", options = { "red", "blue", { label = "Other", input = true } } },
    { header = "Size", options = { "S", "M", "L" }, multiple = true },
  },
  execute = function(_, answer)
    if answer then jig.notify(answer[1] .. ": " .. table.concat(answer[2], ", ")) end
  end,
}
```

Each UI shows a dialog in its own way. A dialog stays open while no UI is attached. A UI that attaches shows it.

While a dialog from an agent's tool or hook is open, UIs show that agent as waiting. A dialog from an action, a timer, or an `agent_quiescent` hook does not affect the agent's state.

`jig.ui.dialog` returns a handle:

- `handle:close()` closes the dialog without an answer.
- `handle:wait()` waits for the user and returns the answer that `execute` receives. It returns `nil` if the dialog is cancelled or closed. A tool's `advance` function can wait. A stop of the turn stops the wait and closes the dialog.

[examples/tools/question.lua](../examples/tools/question.lua) is a tool that asks the user questions and waits for the answers.

A `tool_call` hook may return a dialog handle. The tool call waits for the response. The return value of the dialog's `execute` function becomes the hook's result. Without `execute`, any answer lets the call run. A cancelled dialog blocks the call. See [Hooks](tools-and-hooks.md#hooks).

`jig.ui.dialog` is also available in the sandboxed `lua` tool. Unclosed dialogs close automatically when a `lua` script exits.

## Parts

A tool's rendered body, a surface's `body`, and other rich content can be a list of parts. Each part requires a `title`, a `bundle` of content by MIME type, `actions`, or `layout = "tabs"` with `parts`.

```lua
{
  {
    title = "src",
    fold = "expanded",
    parts = {
      {
        id = "src/main.zig",
        title = { "main.zig ", { "+17", { role = "added" } }, " ", { "-2", { role = "removed" } } },
        fold = "collapsed",
        bundle = { ["text/x-diff"] = diff },
      },
    },
  },
}
```

- `title` accepts [styled text](#styled-text). Text without a role uses the `normal` role in a part that folds and the `muted` role in other parts.
- `fold` lets the user open and close the part under its title. Its value, `"collapsed"` or `"expanded"`, sets how the part first shows. A part with `fold` requires a `title`. Direct children of a `layout = "tabs"` part cannot set `fold`.
- `layout` sets how direct child `parts` are arranged: `"stack"` (default) stacks them vertically, and `"tabs"` renders them as an interactive tab bar showing one active child panel at a time. `"tabs"` requires at least one child in `parts`, and each direct child must have a non-empty `title` and no `fold`.
- `parts` lists the child parts under this part. They render after its `bundle`. Closing a folded part hides its `bundle` and its `parts`. Each hidden part keeps its open or closed state. Parts nest at most 16 levels deep.
- `id` identifies a part among its siblings. It defaults to the part's position. Set it when the list can change order or length so UIs keep fold and tab state across updates.
- `actions` attaches up to 16 declarative action buttons to a part. Each entry is `{ name, label?, icon?, args? }` referencing a registered action by `name`. `label` defaults to `name`. `icon` is an optional UI icon name. `args` is an optional JSON-encodable table (up to 64 KB) passed to the action when clicked. UIs place actions on the part's title row when it has a visible title, or in a compact strip at the top of an untitled part.

```lua
jig.ui.surfaces.set("review", {
  title = "Review",
  body = {
    {
      id = "views",
      layout = "tabs",
      parts = {
        { id = "summary", title = "Summary", bundle = { ["text/markdown"] = summary_md } },
        { id = "diagram", title = "Diagram", bundle = { ["image/svg+xml"] = diagram_svg } },
      },
    },
  },
}, { open = true })
```

After the user opens or closes a fold or selects a tab, an update to the body preserves that selection while the part stays in the body. If the active tab is removed, the UI falls back to the first child. Each UI keeps these choices locally. They are not sent to the core or saved in the session. Folding and tab selection do not change the text that the model reads. A UI that does not support folding or tabs renders every part open and stacked.

- **Web UI:** Renders `layout = "tabs"` as an ARIA tab bar (`role="tablist"` / `role="tab"` / `role="tabpanel"`). Click a tab or use `ArrowLeft`, `ArrowRight`, `Home`, and `End` while focused on a tab button to switch panels. Visited panels stay mounted so nested fold state and scroll position survive tab switches.
- **TUI:** Renders `layout = "tabs"` as a horizontal tab strip with an accented underline under the active tab. Click a tab, or focus the surface pane and press `[` or `]` to cycle tabs or `1` through `9` to jump to a tab directly (while an inline input is focused, those keys type into the input instead). Switching tabs preserves per-tab scroll position, hides images on inactive tabs, and blurs any focused inline input on the outgoing tab.

### Custom MIME types

A part's `bundle` maps MIME types to payloads. Each UI lists the MIME types it supports in `attach.accept`. The core filters each bundle to entries that match the client's `accept` list and falls back to `text/plain` when no entry matches. Include a `text/plain` fallback alongside custom MIME entries when non-interactive or older clients should display a readable summary.

Jig defines two vendor MIME types under `application/vnd.jig.*`:

#### `application/vnd.jig.segments+json`

Styled text segments rendered inline in transcripts, tool bodies, notices, and surfaces.

- Top-level `body` fields accept a [segment](#styled-text) directly (a string, a `{ text, attrs }` span, or a list of spans), which the core converts to a `Block`.
- Inside `part.bundle["application/vnd.jig.segments+json"]`, pass a `Block` table `{ text = string, runs = { { start = int, len = int, style = { role = ..., bold = ..., italic = ..., prefix = ... } } } }`.
- On the wire, the core encodes the `Block` JSON object `{ "text": string, "runs": [{ "start": int, "len": int, "style": { "role"?: string, "bold"?: bool, "italic"?: bool, "prefix"?: bool } }] }`.
- Both the TUI and the web UI accept this MIME type and render each run with its semantic role and text style.

#### `application/vnd.jig.input+json`

A declarative text input that dispatches a registered action via `action_run` when submitted.

```lua
{
  bundle = {
    ["application/vnd.jig.input+json"] = {
      action = "review.ask",
      placeholder = "Ask a follow-up question...",
      label = "Ask",
      icon = "send",
      field = "question",
      args = { surface_id = "mr:42" },
    },
    ["text/plain"] = "Ask a follow-up question in an interactive UI.",
  },
}
```

| Field | Type | Required | Limit | Description |
| --- | --- | --- | --- | --- |
| `action` | `string` | Yes | 128 bytes | Registered action name invoked via `action_run`. Must be non-empty UTF-8 with no ASCII control characters. |
| `placeholder` | `string` | No | 256 bytes | Hint text shown when the field is empty. No ASCII control characters. |
| `label` | `string` | No | 64 bytes | Submit button label. Defaults to `"Submit"` when omitted. No ASCII control characters. |
| `icon` | `string` | No | 64 bytes | Optional submit button icon name (built-in or registered via `ui.options.icons`). No ASCII control characters. |
| `value` | `string` | No | 4096 bytes | Initial text in the input field (newlines allowed; other ASCII control characters rejected). Updating a surface preserves the user's draft unless `value` changes. |
| `field` | `string` | No | 64 bytes | Argument key holding the submitted text. Defaults to `"text"`. Must be non-empty with no ASCII control characters. |
| `args` | `table` (JSON object) | No | 64 KB | Base arguments merged before `[field]`. The submitted text replaces any existing key with the same name as `field`. |

Unknown keys and non-object `args` (such as Lua arrays) are rejected when constructing the part in Lua.

Submitting merges `args` with `{ [field] = typed_text }` and sends `action_run` targeting the surface's owning agent (or the pane's agent in a transcript).

- **Web UI:** Renders an inline form with a text field and submit button. Pressing `Enter` or clicking the button submits the action, disables the controls while the request runs, and clears the field on success. On error, the web UI shows an error toast and keeps the typed text.
- **TUI:** Renders a full-width, wrapping multiline bordered input box with a hoverable rounded pill submit button (or `[label]` when vector icons are disabled). When `icon` resolves in the icon cache, the button shows the vector icon and plays a one-shot checkmark transition on submit. Clicking the field focuses it. The [key bindings](keys.md) then apply to the field: editing actions change its text. When no turn can be interrupted, `Ctrl+C` clears the text, then leaves an empty field. Pressing `Enter` or `Alt+Enter`, or clicking the submit button, dispatches the action, clears the draft, and returns focus to normal TUI keys. Pressing `Esc` or clicking outside blurs the field while keeping the draft.
- **Fallback:** UIs that do not list `application/vnd.jig.input+json` in `attach.accept` receive the part's `text/plain` (or other accepted) bundle entry instead.

## Surfaces

Named surfaces are side views displayed alongside agent transcripts in attached UIs. Both extension Lua and the sandboxed `lua` tool manage surfaces through `jig.ui.surfaces`:

- `jig.ui.surfaces.set(id, surface?, opts?)`: creates or updates surface `id`, or removes it when `surface` is `nil`.
  - `surface` is `{ title?, body, data?, actions? }`. `body` accepts plain text, styled spans, or a list of [parts](#parts). A UI requests a form that it prefers from a [converter](tools-and-hooks.md#converters-jigconverter) when the part becomes visible. `data` is an optional JSON-encodable payload delivered incrementally to interactive HTML/SVG views via `window.jig.onUpdate` without reloading the iframe. `actions` is an allowlist of session action names callable via `window.jig.action`.
  - `opts` accepts `{ persist?: boolean, open?: boolean }`. Set `persist = true` to save the surface in the session journal across restarts. Otherwise the surface stays in memory for live UIs and does not write journal records or artifacts. Set `open = true` to request that attached UIs open or display the surface pane. The default is `false` so background updates do not open or switch panes. The `display` tool requests `open = true` when targeting a surface.
- `jig.ui.surfaces.get(id)`: returns `{ id, agent, title, body, data?, actions, version, views }` or `nil`. Each entry in `views` is `{ ui, cols?, rows?, width?, height? }` for an active UI pane displaying the surface. `agent` is the ID of the agent that owns the surface: the agent that last updated it, or the root agent when an extension updated it.
- `jig.ui.surfaces.list()`: returns all live surfaces in creation order.

```lua
jig.ui.surfaces.set("status", {
  title = "Build status",
  body = { "Status: ", { "passing", { role = "added", bold = true } } },
})
```

Removing a surface (via `jig.ui.surfaces.set(id, nil)` or the `surface_remove` request from a UI) emits `surface_removed` so attached UIs close panes viewing it. Attached UIs report active surface pane dimensions with the `surface_view` request, which updates `views` and triggers [`surface_view`](tools-and-hooks.md#surface_view) hooks. Persisted and non-persisted surfaces each retain up to 64 live entries with separate LRU eviction.
