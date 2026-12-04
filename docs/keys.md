# Keys and actions

## Bind keys

Key bindings belong to each UI. In the TUI, configure them through `event.options.keys` and `event.options.modes` in a `ui_attach` hook (see [Terminal UI](tui.md#options)).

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

A key can have multiple bindings. When a key is pressed, the TUI checks entries from newest to oldest and runs the first binding whose action is currently available. A sequence prefix always counts as available, while a plain binding runs when available and falls through to older bindings otherwise. For example, `ctrl+c` stops an active run, clears a non-empty editor when idle, or quits when the editor is empty. Unbound keys go to the editor.

Adding a binding does not remove older bindings of the same key. The older binding still runs when the new action is not available. For example, adding `{ key = "ctrl+l", action = "compact" }` compacts when idle, while during a run `compact` is unavailable so `ctrl+l` opens the model picker from the default binding.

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
- `tui.submit_now` (`alt+enter`): sends the editor's prompt and interrupts an active turn without an interrupted notice. When the editor is empty, passes through to `send_now`.
- `tui.newline` (`shift+enter`, `ctrl+j`)
- `tui.cursor_home` (`ctrl+a`), `tui.cursor_end` (`ctrl+e`), `tui.cursor_left` (`ctrl+b`), `tui.cursor_right` (`ctrl+f`), `tui.word_left` (`alt+b`), `tui.word_right` (`alt+f`)
- `tui.delete_word_back` (`ctrl+w`), `tui.delete_word_forward` (`alt+d`), `tui.delete_to_start` (`ctrl+u`), `tui.delete_to_end` (`ctrl+k`), `tui.delete_forward` (`ctrl+d`)
- `tui.clear_prompt`, `tui.quit` (`ctrl+c`)
- `tui.page_up`, `tui.page_down` (`pageup`, `pagedown`, `transcript/pageup`, `transcript/pagedown`)
- `tui.scroll_bottom` (unbound, also in the command palette): jumps to the bottom of the transcript and resumes following new output.
- `tui.cycle_tools` (`ctrl+o`), `tui.cycle_thinking` (`shift+tab`): step through the values of the `tools` and `thinking` [TUI options](tui.md#options).
- `tui.toggle_timestamps` (unbound, also in the command palette): shows or hides the time of each prompt, reply and tool call.
- `tui.set_view` (unbound): sets the thinking display, the tools display or both. Values that the TUI does not know show a notice:

```lua
table.insert(event.options.keys, {
  key = "f2",
  action = "tui.set_view",
  args = { thinking = "expanded", tools = "expanded" },
})
```

- `tui.cycle_model` (`ctrl+p`), `tui.cycle_level` (`ctrl+t`), `tui.pick_model` (`ctrl+l`), `tui.pick_thinking` (unbound)
- `tui.command_palette` (`ctrl+shift+p`)
- `tui.new_session`, `tui.resume_session`, `tui.rename_session` (unbound, also in the command palette): start a new session in a fresh core, open the session picker to switch to another saved or live session without stopping the current run, or set and clear the focused pane's agent title. The root agent's title is the session title.
- `tui.open_agent` (`ctrl+s>v`, `ctrl+s>s` and `ctrl+s>c`, also in the command palette): available while a child agent runs. Opens a new pane with an agent's transcript and prompt box and moves the focus to it. Accepts `{ id = "agent", split = "vertical" }`. Without `id`, it opens a list of the root agent and the running child agents. Each entry shows the agent's state and its current activity. `split = "vertical"` puts the new pane to the right of the pane with the focus. `split = "horizontal"` puts it below. `split = "tab"` puts it in a new tab after the current tab. The default is `"vertical"`. Panes side by side share the width equally, and panes one above the other share the height equally. The TUI refuses a split that leaves a pane too small and shows a notice. Several panes can show the same agent. Each one keeps its own scroll position and draft. A prompt, an action, `esc` and the model and level pickers apply to the agent of the pane with the focus. See [Child agents](configuration.md#child-agents).
- `tui.focus_pane` (`ctrl+s>h`, `ctrl+s>j`, `ctrl+s>k`, `ctrl+s>l`, the `ctrl+s` arrow keys, and `ctrl+s>w`): available while the current tab has more than one pane. Accepts `{ to = "left" }`. `to` is `"left"`, `"right"`, `"up"`, `"down"` or `"next"`. A direction moves the focus to the nearest pane on that side. `"next"` moves it to the next pane in layout order and wraps around. Moving the focus ends a zoom. A click on a pane also moves the focus to it. The mouse wheel scrolls the pane under the pointer.
- `tui.close_pane` (`ctrl+s>q`, also in the command palette): available while more than one pane is open. Closes the pane with the focus. When no other pane shows its agent, the TUI stops receiving that agent's messages. The focus moves to the pane before it in layout order, or to the next one when it is first. Closing the last pane of a tab closes the tab.
- `tui.close_other_panes` (`ctrl+s>o`, also in the command palette): available while the current tab has more than one pane. Closes every pane of the tab except the one with the focus.
- `tui.zoom_pane` (`ctrl+s>z`, also in the command palette): available while the current tab has more than one pane. Shows the pane with the focus on the full screen. Run it again to show every pane. Opening a pane or moving the focus also shows every pane again.
- `tui.focus_tab` (`ctrl+s>n`, `ctrl+s>p` and `ctrl+s>1` to `ctrl+s>9`): available while more than one tab is open. Accepts `{ to = "next" }`. `to` is `"next"`, `"previous"` or a tab number from 1. `"next"` and `"previous"` wrap around. A click on a tab in the tab bar also shows that tab. Each tab keeps its own panes, focus and zoom.
- `tui.close_tab` (`ctrl+s>x`, also in the command palette): available while more than one tab is open. Closes the current tab and its panes. The TUI stops receiving the messages of agents that no other pane shows. The tab before it shows, or the next one when it is first.
- `tui.restart` (`ctrl+shift+r`)
- `tui.suspend` (`ctrl+z`)
- `tui.open_editor` (`ctrl+s>e`, also in the command palette): suspends the TUI, opens `$VISUAL` (falling back to `$EDITOR`), and restores the TUI on exit. With no arguments, edits the current prompt in a temporary Markdown file and replaces the prompt when the editor exits with status 0. With `{ path = "..." }`, opens that file directly (relative paths resolve from the session working directory).
- `tui.enter_mode` (`ctrl+s>t` for `transcript`, `ctrl+s>b` for `jobs`): pushes a named mode onto the mode stack. Accepts `{ name = "mode", once = false }`. With `once = true`, the mode exits automatically after one action runs.
- `tui.exit_mode` (`transcript/esc`, `jobs/esc`): pops the top mode from the mode stack. `esc` also pops the top mode unless the mode binds `esc`.
- `tui.exit_all_modes` (unbound): clears the mode stack.
- `tui.show_keys` (unbound globally; `?` in any exclusive mode or pending key prefix, also in the command palette): toggles the non-modal key-bindings popup for the current prefix, active mode, or global bindings.
- `tui.focus_next` (`transcript/j`, `transcript/down`), `tui.focus_prev` (`transcript/k`, `transcript/up`), `tui.focus_first` (`transcript/g`), `tui.focus_last` (`transcript/G`): move the transcript focus cursor across messages, thinking blocks, coalesced groups, and tool calls.
- `tui.toggle_focused` (`transcript/enter`, `transcript/space`): expand or collapse the focused tool call, thinking block, or coalesced group.
- `tui.copy_focused` (`transcript/y`): quote the focused item into the prompt. Accepts `{ as = "source" | "rendered" }` like `tui.copy_to_prompt`.
- `tui.scroll_focused_down` (`transcript/ctrl+d`), `tui.scroll_focused_up` (`transcript/ctrl+u`): scroll the body of a focused open tool call. Accepts `{ lines = N }` (default `1`; default bindings use `5`).
- `tui.job_next` (`jobs/j`, `jobs/down`), `tui.job_prev` (`jobs/k`, `jobs/up`): move selection across the running and ended background jobs of the focused pane's agent in `jobs` mode.
- `tui.job_open` (`jobs/enter`): open the selected job's tool call row in `transcript` mode.
- `tui.job_stop` (`jobs/x`): stop the selected running background job.
- `tui.copy_to_prompt` (`ctrl+y`): available while transcript text is selected. Quotes the selected text at the cursor on its own lines, followed by a blank line. Selected Markdown copies as source by default (`{ as = "source" }`). Use `{ as = "rendered" }` to copy text as displayed:

```lua
table.insert(event.options.keys, {
  key = "ctrl+y",
  action = "tui.copy_to_prompt",
  args = { as = "rendered" },
})
```

### Core actions

Core actions are available only in specific states:

- `interrupt` (`ctrl+c`, `esc`): available during an active run or while an extension action's function runs. Stops both.
- `recall` (`alt+up`): available while prompts are queued. Returns queued prompts to the editor while the run continues.
- `send_now` (`alt+enter` when editor is empty): available while prompts are queued during an active run. Interrupts the current turn without a notice and sends queued prompts immediately in the same run.
- `compact` (unbound): available while idle with a usable model. Accepts `{ instructions = "..." }` to guide the summary:

```lua
table.insert(event.options.keys, {
  key = "ctrl+k",
  action = "compact",
  args = { instructions = "Keep the test names." },
})
```

See [Compaction](configuration.md#compaction).

### Tool actions

A running tool can expose actions named `<tool>.<action>`, such as `bash.stop` (`alt+x`) and `bash.background` (`alt+b`).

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

- `name` must be non-empty, cannot have empty `.` segments, and cannot reuse built-in core action names (`interrupt`, `recall`, `send_now`, `compact`).
- `label` is shown in the command palette. `description` is optional.
- `ui` is optional: a UI name (such as `"tui"`) or a list of UI names. When set, only attached UIs whose name matches see or can run the action. Omit `ui` to expose the action to every UI.
- `execute(ctx, args)` runs asynchronously: the editor and other keys stay responsive while it runs. `interrupt` stops it.
- Registering an existing name replaces its label, description, and function.

## Trigger actions from Lua

`ctx.actions` is a read-only nested table of the core, tool, and extension actions that the agent of `ctx` can run now. Each leaf entry contains `name`, `label`, `description` (when set), and `trigger()`. A context without an agent has no `ctx.actions`.

```lua
jig.on("turn_end", function(ctx)
  local background = ctx.actions.bash and ctx.actions.bash.background
  if background then
    print(background.label)
    background.trigger()
  end
end)
```

`trigger()` takes no arguments, runs the action for the agent of `ctx`, and returns `false` if the action is no longer available when invoked.

To invoke a UI's own action from Lua, call `jig.ui.action(name, args?)` with `"<ui>.<action>"` and an optional JSON-encodable table of arguments:

```lua
jig.ui.action("tui.set_view", { thinking = "expanded" })
```

Inside a `jig.action` callback triggered by a UI, `jig.ui.action` targets that UI. Outside one, it targets every matching attached UI that declared the action. It returns `false` when no matching attached UI declares the action.
