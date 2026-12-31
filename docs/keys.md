# Keys and actions

## Bind keys

Key bindings belong to each UI. The web UI has fewer key features and its own actions (see [Web UI](web.md#key-bindings)). In the TUI, configure key bindings through `event.options.keys` and `event.options.modes` in a `ui_attach` hook (see [Terminal UI](tui.md#options)).

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  local keys = event.options.keys
  table.insert(keys, { key = "ctrl+g", action = "interrupt" })
  table.insert(keys, { key = "ctrl+s", action = "tui.submit" })
  table.insert(keys, { key = "ctrl+k", action = "compact", args = { instructions = "Keep the test names." } })
end)
```

Each entry in `event.options.keys` is `{ key, action?, args? }`. Entries are ordered oldest first, with default bindings pre-populated before hooks run. To bind a key to Lua code, register the code as an action with [`jig.action`](#extension-actions) and bind its name.

A key specification joins modifiers and one base key with `+`, such as `ctrl+shift+r`, `alt+b`, `esc`, `enter`, `pageup`, or `f1`. Case and modifier order do not matter, except a bare uppercase letter such as `G` means `shift+g`.

- Modifiers: `ctrl` (`control`), `alt` (`opt`, `option`), `shift`, `super` (`cmd`, `command`, `meta`, `win`).
- Named base keys: `esc` (`escape`), `enter` (`return`), `tab`, `space`, `backspace`, `delete`, `insert`, `left`, `right`, `up`, `down`, `home`, `end`, `pageup`, `pagedown`, `f1`–`f12`. Any other single printable character is also valid, except `+` and `>`.
- Sequences join keys with `>`, such as `ctrl+s>t` or `ctrl+s>a>b`. While a prefix is pending, `esc` cancels it and any unmatched key cancels and is dropped.
- Mode bindings prefix a key or sequence with `<mode>/`, such as `transcript/j` or `resize/ctrl+s>l`. Mode names use lowercase ASCII letters, digits, `_`, and `-`.

A key can have multiple bindings. When a key is pressed, the TUI checks entries from newest to oldest and runs the first binding whose action is currently available. A sequence prefix always counts as available, while a plain binding runs when available and falls through to older bindings otherwise. For example, `ctrl+c` stops an active turn, clears a non-empty editor when idle, or quits when the editor is empty. Unbound keys go to the editor.

Adding a binding does not remove older bindings of the same key. The older binding still runs when the new action is not available. For example, adding `{ key = "ctrl+l", action = "compact" }` compacts when idle, while during a turn `compact` is unavailable so `ctrl+l` opens the model picker from the default binding.

To remove a default binding, filter it out of `event.options.keys`, or add `{ key = "..." }` with `action = nil` to block it:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  table.insert(event.options.keys, { key = "ctrl+z" })
  table.insert(event.options.keys, { key = "ctrl+l" })
  table.insert(event.options.keys, { key = "ctrl+l", action = "compact" })
end)
```

The optional `args` table must be JSON-encodable. The action receives it each time the key runs it.

## Actions

### UI actions

Each UI defines and executes its own actions. Bind them as `<ui>.<action>` (for example, `tui.submit`). Binding an unknown TUI action emits a notice on attach.

The TUI has these actions, with their default keys:

- `tui.submit` (`enter`)
- `tui.submit_now` (`alt+enter`): sends the editor's prompt and interrupts an active step without an interrupted notice. When the editor is empty, passes through to `send_now`. In a text field, it submits the field.
- `tui.newline` (`shift+enter`, `ctrl+j`)
- `tui.cursor_home` (`ctrl+a`), `tui.cursor_end` (`ctrl+e`), `tui.cursor_left` (`ctrl+b`), `tui.cursor_right` (`ctrl+f`), `tui.word_left` (`alt+b`), `tui.word_right` (`alt+f`)
- `tui.delete_word_back` (`ctrl+w`), `tui.delete_word_forward` (`alt+d`), `tui.delete_to_start` (`ctrl+u`), `tui.delete_to_end` (`ctrl+k`), `tui.delete_forward` (`ctrl+d`)
- The cursor and delete actions also edit text in dialogs and in the search. There, only single keys run them.
- `tui.clear_prompt` (`ctrl+c`): clears the editor or the focused text field. Leaves an empty text field. In a surface pane, focuses a prompt, and opens a pane if none shows one.
- `tui.quit` (`ctrl+c`)
- `tui.detach` (`ctrl+s>d`, also in the command palette): closes the TUI, even during a turn. The turn continues if another UI is connected to the core. See [Sessions](tui.md#sessions).
- `tui.page_up`, `tui.page_down` (`pageup`, `pagedown`, `transcript/pageup`, `transcript/pagedown`)
- `tui.scroll_bottom` (unbound, also in the command palette): jumps to the bottom of the transcript and resumes following new output.
- `tui.prev_prompt` (`shift+up`, `transcript/[`, `transcript/shift+up`), `tui.next_prompt` (`shift+down`, `transcript/]`, `transcript/shift+down`), also in the command palette: available in panes that show an agent. They scroll to your previous or next prompt. After the last prompt, `tui.next_prompt` jumps to the bottom and leaves `transcript` mode. `tui.next_prompt` is available while the transcript does not follow new output. In `transcript` mode, both move the focus cursor to the prompt.
- `tui.cycle_tools` (`ctrl+o`), `tui.cycle_thinking` (`shift+tab`): step through the values of the `tools` and `thinking` [TUI options](tui.md#options).
- `tui.toggle_timestamps` (unbound, also in the command palette): shows or hides the time of each prompt, reply and tool call.
- `tui.set_view` (unbound): sets the thinking display, the tools display or both. Values that the TUI does not support show a notice:

```lua
table.insert(event.options.keys, {
  key = "f2",
  action = "tui.set_view",
  args = { thinking = "expanded", tools = "expanded" },
})
```

- `tui.cycle_model` (`ctrl+p`), `tui.cycle_level` (`ctrl+t`), `tui.pick_model` (`ctrl+l`), `tui.pick_thinking` (unbound)
- `tui.command_palette` (`ctrl+shift+p`)
- `tui.new_session`, `tui.resume_session`, `tui.rename_session`, `tui.session_info` (unbound, also in the command palette): start a new session in a fresh core, open the session picker to switch to another saved or live session without stopping the current turn, set and clear the focused pane's agent title (the root agent's title is the session title), or show the current session's ID, paths, counts, and usage.
- `tui.open_pane` (`ctrl+s>v`, `ctrl+s>s`, and `ctrl+s>c`, also in the command palette): opens a new pane and focuses it. Accepts `{ split = "vertical", id? }`. `id` defaults to the focused pane's agent. `split = "vertical"` (default) puts the new pane to the right of the focused pane. `split = "horizontal"` puts it below. `split = "tab"` opens a new tab after the current tab. Side-by-side panes share width equally; stacked panes share height equally. The TUI refuses a split that leaves a pane too small and shows a short message. Multiple panes can show the same agent while keeping separate scroll positions and drafts. Prompts, actions, `esc`, and model/level pickers target the focused pane's agent.
- `tui.pick_agent` (`ctrl+s>a`, also in the command palette): available while the session has a child agent. Switches the focused pane to another agent. Accepts `{ id? }`. Without `id`, opens a picker listing the root agent and every child agent with each agent's state and current activity. When no pane remains on the previous agent, the TUI unsubscribes from it. See [Child agents](configuration.md#child-agents).
- `tui.pick_surface` (`ctrl+s>S`, also in the command palette): available while the session has a persistent surface. Accepts `{ id?, split? }`, where `split` is `"vertical"`, `"horizontal"`, or `"tab"`. Without `id`, opens a picker listing the session's surfaces ordered by most recent update. Without `split`, focuses a pane already showing the surface, reuses the focused or current-tab surface pane in place, or opens a vertical split. With `split`, opens a new pane in that layout.
- `tui.remove_surface` (unbound, also in the command palette): available while the session has a surface. Accepts `{ id? }`. With `id`, removes that surface. Without `id`, asks before it removes the surface in the focused pane, or opens a picker of the surfaces when the pane shows an agent. Removing a surface closes its panes in every UI.
- `tui.focus_pane` (`alt+h`, `alt+j`, `alt+k`, `alt+l`, `ctrl+s>h`, `ctrl+s>j`, `ctrl+s>k`, `ctrl+s>l`, the `ctrl+s` arrow keys, and `ctrl+s>w`): available while the current tab has more than one pane. Accepts `{ to = "left" }`, where `to` is `"left"`, `"right"`, `"up"`, `"down"`, or `"next"`. Directions focus the nearest pane on that side; `"next"` cycles in layout order and wraps around. Moving focus ends zoom. Clicking a pane focuses it, and the mouse wheel scrolls the pane under the pointer.
- `tui.close_pane` (`ctrl+s>q`, also in the command palette): available while more than one pane is open. Closes the focused pane. When no other pane shows its agent, the TUI unsubscribes from that agent. Focus moves to the previous pane in layout order, or the next one when it was first. Closing a tab's last pane closes the tab.
- `tui.close_other_panes` (`ctrl+s>o`, also in the command palette): available while the current tab has more than one pane. Closes every pane in the tab except the focused one.
- `tui.zoom_pane` (`ctrl+s>z`, also in the command palette): available while the current tab has more than one pane. Zooms the focused pane to fill the screen. Running it again, opening a pane, or moving focus restores all panes.
- `tui.focus_tab` (`alt+tab`, `alt+1` to `alt+9`, `ctrl+s>n`, `ctrl+s>p`, and `ctrl+s>1` to `ctrl+s>9`): available while more than one tab is open. Accepts `{ to = "next" }`, where `to` is `"next"`, `"previous"`, or a 1-based tab number. `"next"` and `"previous"` wrap around. Clicking a tab in the tab bar switches to it. Each tab keeps its own panes, focus, and zoom.
- `tui.close_tab` (`ctrl+s>x`, also in the command palette): available while more than one tab is open. Closes the current tab and its panes, unsubscribing from agents shown by no other pane. Focus switches to the previous tab, or the next one when it was first.
- `tui.restart` (`ctrl+shift+r`)
- `tui.cancel_restart` (`esc` while a restart is pending, also in the command palette): cancels a latched restart before it begins replacing the core, releasing queued prompts.
- `tui.suspend` (`ctrl+z`)
- `tui.open_editor` (`ctrl+s>e`, also in the command palette): suspends the TUI, opens `$VISUAL` (falling back to `$EDITOR`), and restores the TUI on exit. With no arguments, edits the current prompt, or the focused text field, in a temporary Markdown file and replaces its text when the editor exits with status 0. With `{ path = "..." }`, opens that file directly (relative paths resolve from the focused pane's agent working directory, falling back to the session working directory).
- `tui.paste_image` (`ctrl+v`, also in the command palette): requests an image from the system clipboard over the Kitty clipboard protocol (OSC 5522) and inserts it into the prompt as a marker such as `[image #1 png 34 KB]`. The marker stays in the prompt text. The image goes to the model with the prompt. Models without image input get a note in its place. In terminals that support mode 5522 (such as Kitty, Ghostty, and Rex), normal paste (`cmd+v` or `ctrl+shift+v`) also pastes images directly, including over SSH. A pasted path to an image file, as a terminal inserts for a dropped file, also becomes a marker. Each image can be at most 5 MB. Normal paste prefers `text/markdown` over `text/plain` when the clipboard has both.
- `tui.enter_mode` (`ctrl+s>t` for `transcript`, `ctrl+s>b` for `jobs`): pushes a named mode onto the mode stack. Accepts `{ name = "mode", once = false }`. With `once = true`, the mode exits automatically after one action runs.
- `tui.exit_mode` (`transcript/esc`, `jobs/esc`): pops the top mode from the mode stack. `esc` also pops the top mode unless the mode binds `esc`.
- `tui.exit_all_modes` (unbound): clears the mode stack.
- `tui.show_keys` (`ctrl+/` in any mode or none, `?` after a key prefix or in an exclusive mode other than `search`, also in the command palette): toggles the non-modal key-bindings popup for the current prefix, active mode, or global bindings.
- `tui.focus_next` (`transcript/j`, `transcript/down`), `tui.focus_prev` (`transcript/k`, `transcript/up`), `tui.focus_first` (`transcript/g`), `tui.focus_last` (`transcript/G`): move the transcript focus cursor across messages, thinking blocks, coalesced groups, tool calls, and the titles of [parts](ui.md#parts) that fold.
- `tui.toggle_focused` (`transcript/enter`, `transcript/space`): expand or collapse the focused tool call, thinking block, incoming agent message, coalesced group, or part.
- `tui.copy_focused` (`transcript/y`): quote the focused item into the prompt and focus the prompt. Expand an incoming agent message before quoting it. A focused part includes the parts under it, open or closed. Accepts `{ as = "source" | "rendered" }` like `tui.copy_to_prompt`.
- `tui.open_agent` (`transcript/o`): open a pane on the focused agent message's sender or on the child agent the focused call started. Accepts `{ split = "vertical" | "horizontal" | "tab" }` like `tui.open_pane`. The default is `"vertical"`.
- `tui.scroll_focused_down` (`transcript/ctrl+d`), `tui.scroll_focused_up` (`transcript/ctrl+u`): scroll the body of a focused open tool call. Accepts `{ lines = N }` (default `1`; default bindings use `5`).
- `tui.search` (`ctrl+shift+f`, also in the command palette): [searches the transcript](tui.md#searching-the-transcript) and enters the `search` mode.
- `tui.search_older` (`search/up`), `tui.search_newer` (`search/down`, `search/shift+enter`): go to the next match above or below.
- `tui.search_open` (`search/enter`): goes to the older match. In a search of every agent, closes the search and stays at the match.
- `tui.search_filter` (`search/tab`, `search/shift+tab`): changes which entries the search covers. Accepts `{ to = "next" | "previous" }`.
- `tui.search_scope` (`search/ctrl+shift+f`): switches between the focused agent and every agent.
- `tui.search_list` (`search/ctrl+l`): shows or hides the list of matches.
- `tui.search_group` (`search/ctrl+g`): groups the matches of every agent by agent, or sorts them by time.
- `tui.job_next` (`jobs/j`, `jobs/down`), `tui.job_prev` (`jobs/k`, `jobs/up`): move selection across the running and ended background jobs of the focused pane's agent in `jobs` mode.
- `tui.job_open` (`jobs/enter`): open the selected job's tool call row in `transcript` mode.
- `tui.job_stop` (`jobs/x`): stop the selected running background job.
- `tui.copy_to_prompt` (`ctrl+y`): available while transcript text is selected. Quotes the selected text at the prompt's cursor on its own lines, followed by a blank line, and focuses the prompt. In a surface pane, uses the prompt of the surface's agent, or the root agent's prompt if no pane shows that agent. Selected Markdown copies as source by default (`{ as = "source" }`). Use `{ as = "rendered" }` to copy text as displayed:

```lua
table.insert(event.options.keys, {
  key = "ctrl+y",
  action = "tui.copy_to_prompt",
  args = { as = "rendered" },
})
```

### Core actions

Core actions are available only in specific states:

- `interrupt` (`ctrl+c`, `esc`): available during an active turn or while an extension action's function runs. Stops the active turn and returns queued prompts to the editor, while background jobs and child agents keep running. In a surface pane, stops the turn of the surface's agent.
- `stop` (unbound): available while the agent or an agent below it runs or has running jobs. Ends their runs and stops their jobs. The agent's queued prompts return to the editor.
- `recall` (`alt+up`): available while the user's prompts are queued. Returns them to the prompt and focuses it while the turn continues. Messages from other agents stay in the queue.
- `send_now` (`alt+enter` when editor is empty): available while prompts are queued during an active turn. Interrupts the current step without a notice and sends queued prompts immediately in the same turn.
- `compact` (unbound): available while idle with a usable model. Accepts `{ instructions = "..." }` to guide the summary:

```lua
table.insert(event.options.keys, {
  key = "ctrl+k",
  action = "compact",
  args = { instructions = "Keep the test names." },
})
```

See [Compaction](configuration.md#compaction).
- `mcp_refresh` (unbound): available when MCP servers are configured. Refreshes the tool catalogs of connected servers without restarting the core. Accepts `{ server = "<name>" }` to target one server, or omits `server` to refresh all connected servers.
- `mcp_connect` (unbound): available when MCP servers are configured. Connects to a server or starts its command. Accepts `{ server = "<name>" }` to target one server, or omits `server` to connect all servers that are not connected.
- `set_transcription_model` (unbound): available when a [transcription model](configuration.md#transcription-model) other than the active one can be selected. Selects the model that transcribes voice prompts. Accepts `{ model = "provider/name" }`, or `{ model = "auto" }` for automatic selection.
- `convert` (hidden): available when an extension registered a [converter](tools-and-hooks.md#converters-jigconverter) for a code block language. UIs run it to show a code block as a diagram. See [Convert code blocks](protocol.md#convert-code-blocks).

### Tool actions

Every running foreground tool call exposes `tool_stop` (`alt+x`). Running calls whose tool allows background execution (`background` is not `false`) also expose `tool_background` (`alt+b`).

A key for a tool action acts on the one running call that offers the action. When several running calls offer it, the key opens a picker with an entry for each call and one entry for all of them. The command palette lists the actions of each running call. Each running call also shows its actions as buttons, with the key when only that call offers the action.

### Extension actions

Use `jig.action` to register named actions from Lua. Registered actions appear in the command palette and `ctx.actions`, and can be bound in `event.options.keys`:

```lua
jig.action {
  name = "git.status",
  label = "Git status",
  description = "Show working tree changes",
  execute = function(_, args)
    local result, err = jig.exec({ "git", "status", "-s" })
    jig.notify(result and result.stdout or err)
  end,
}

jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  table.insert(event.options.keys, { key = "f5", action = "git.status" })
end)
```

- `name` must be `namespace.name`. Each part starts with a lowercase letter and contains only lowercase letters, digits, and underscores. The namespace `jig` is reserved. The names of built-in actions have no namespace.
- `label` is shown in the command palette. `label` is optional when `hidden` is `true`. `description` is optional.
- `hidden` is optional (`false` by default). Set `hidden = true` to omit the action from direct user pickers such as command palettes while still exposing it to UIs, `ctx.actions`, and allowlisted surfaces.
- `ui` is optional: a UI name (such as `"tui"`) or a list of UI names. When set, only attached UIs whose name matches receive or run the action. Omit `ui` to expose the action to every UI.
- `params` is an optional ordered list of parameter specs. Before running the action from a palette or keybinding, the UI collects missing parameters in order and passes them in `args`. The core rejects `action_run` calls that omit a `required` parameter.
  - Each parameter has `name` (the key in `args`), optional `label`, `description`, `required` (default `true`), `prompt` (defaults to the value of `required`), `placeholder`, `value`, `selected` (1-based index or list), `multiple`, `custom`, and `skipsingle`.
  - `options` accepts a static list of strings or `{ label, detail?, value? }` tables, or a function `function(ctx, args)` that runs asynchronously on `action_options` and returns either a choice list or `{ options?, selected?, value?, placeholder? }`. Earlier parameters are already populated in `args`.
  - When `skipsingle = true` and a non-custom choice parameter resolves to one option, the UI selects it automatically without prompting.
  - Keybindings with `args` prefill matching parameters and skip prompting for them.
- `execute(ctx, args)` runs asynchronously: the editor and other keys stay responsive while it runs. `interrupt` stops it. Any JSON-encodable return value is sent back in the `action_run` response (for example, to `window.jig.action` callers on an allowlisted surface).
- Registering an existing name replaces its specification and function.

## Trigger actions from Lua

`ctx.actions` is a read-only nested table of core and extension actions available to `ctx`'s agent. Each leaf entry contains `name`, `label`, `description` (when set), and `trigger()`.

`ctx.calls` is a read-only list of the agent's running calls, in the order they started. Each call contains `id`, `name` (the tool's name), and `actions`, a table of the call's actions by name with the same entries as `ctx.actions`.

A context without an agent has no `ctx.actions` and no `ctx.calls`.

```lua
jig.action {
  name = "demo.background_all",
  label = "Run all calls in background",
  execute = function(ctx)
    for _, call in ipairs(ctx.calls) do
      local background = call.actions.tool_background
      if background then background.trigger() end
    end
  end,
}
```

`trigger()` takes no arguments. It runs the action for `ctx`'s agent, or for the call in `ctx.calls`. It returns `false` if the action is no longer available when invoked.

To invoke a UI's own action from Lua, call `jig.ui.action(name, args?)` with `"<ui>.<action>"` and an optional JSON-encodable table of arguments:

```lua
jig.ui.action("tui.set_view", { thinking = "expanded" })
```

Inside a `jig.action` callback triggered by a UI, `jig.ui.action` targets that UI. Outside one, it targets every attached UI that declares the action. Set `opts.ui` to the id of one UI from `jig.ui.list()` to target that UI. `jig.ui.action` returns a call, or `nil` and an error when no such UI is attached.

Each UI that runs the action returns one result. A result has the UI's `ui` and `name`, and either the action's `result` or an `error`. Iterate the results in the order they arrive:

```lua
for r in jig.ui.action("nvim.cursor"):results() do
  if r.result then print(r.name, r.result.line) end
end
```

The loop waits for each result. Leaving the loop early cancels the results that did not arrive. To handle each result without waiting, pass `execute`:

```lua
jig.ui.action("nvim.cursor", nil, {
  execute = function(ctx, r) print(r.name, r.error or r.result.line) end,
})
```

A result has an `error` when the UI detaches or the core stops before the UI replies.
