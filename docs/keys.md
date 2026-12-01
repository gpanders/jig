# Keys and actions

## Bind keys

Use `jig.bind`, `jig.unbind`, and `jig.bindings` to manage key bindings.

```lua
jig.bind("ctrl+g", "interrupt")
jig.bind("ctrl+s", "tui:submit")
jig.bind("ctrl+k", "compact", { instructions = "Keep the test names." })
jig.unbind("esc")
jig.unbind("ctrl+c", "interrupt")
```

Each binding names an action and can give it an `args` table. To bind a key to Lua code, register the code as an action with [`jig.action`](#extension-actions) and bind its name.

A key specification joins modifiers and one base key with `+`, such as `ctrl+shift+r`, `alt+b`, `esc`, `enter`, `pageup`, or `f1`. Case and modifier order do not matter.

- Modifiers: `ctrl` (`control`), `alt` (`opt`, `option`), `shift`, `super` (`cmd`, `command`, `meta`, `win`).
- Named base keys: `esc` (`escape`), `enter` (`return`), `tab`, `space`, `backspace`, `delete`, `insert`, `left`, `right`, `up`, `down`, `home`, `end`, `pageup`, `pagedown`, `f1`–`f12`. Any other single printable character is also valid, except `+`.

A key can have multiple bindings. When a key is pressed, Jig runs the newest binding whose action is currently available. For example, `ctrl+c` stops an active run, clears a non-empty editor when idle, or quits when the editor is empty. A UI handles a key that has no binding itself.

A new binding does not replace an older binding of the same key. The older binding still runs when the action of the new one is not available. For example, after `jig.bind("ctrl+l", "compact")`, `ctrl+l` compacts when idle. During a run, `compact` is not available, so `ctrl+l` opens the model picker of its default binding. To replace a binding, unbind the key first:

```lua
jig.unbind("ctrl+l")
jig.bind("ctrl+l", "compact")
```

The optional `args` table must be JSON-encodable. The action receives it each time the key runs it.

`jig.unbind(key)` removes all bindings for `key`. `jig.unbind(key, action)` removes only the bindings of `key` to `action`. Later UI attaches also skip removed default bindings.

`jig.bindings()` returns a list of `{ key, action, args? }` tables, oldest first (defaults first, newest last). The default keys of a UI are in the list once the UI attaches:

```lua
for _, binding in ipairs(jig.bindings()) do
  print(binding.key, binding.action)
end
```

## Actions

### UI actions

Each UI defines and executes its own actions. Bind them as `<ui>:<action>` (for example, `tui:submit`). On attach, the UI registers its actions and default keys below `init.lua` bindings so `init.lua` bindings take precedence. Binding an unknown UI action emits a notice on attach.

`jig.unbind` also removes UI default bindings even when called in `init.lua` before the UI attaches:

```lua
jig.unbind("ctrl+z")
jig.unbind("ctrl+c", "tui:quit")
```

The TUI has these actions, with their default keys:

- `tui:submit` (`enter`)
- `tui:newline` (`shift+enter`, `alt+enter`)
- `tui:clear_prompt`, `tui:quit` (`ctrl+c`)
- `tui:page_up`, `tui:page_down` (`pageup`, `pagedown`)
- `tui:cycle_tools` (`ctrl+o`), `tui:cycle_thinking` (`shift+tab`): step through the values of the `tools` and `thinking` [TUI options](tui.md#options).
- `tui:toggle_timestamps` (unbound, also in the command palette): shows or hides the time of each prompt, reply and tool call.
- `tui:set_view` (unbound): sets the thinking display, the tools display or both. Values that the TUI does not know show a notice:

```lua
jig.bind("f2", "tui:set_view", { thinking = "expanded", tools = "expanded" })
```

- `tui:cycle_model` (`ctrl+p`), `tui:cycle_level` (`ctrl+t`), `tui:pick_model` (`ctrl+l`), `tui:pick_thinking` (unbound)
- `tui:command_palette` (`ctrl+shift+p`)
- `tui:new_session`, `tui:resume_session` (unbound, also in the command palette): start a new session in a fresh core, or open the session picker to switch to another saved or live session without stopping the current run.
- `tui:stop_agent` (unbound, also in the command palette): available while a subagent runs. Opens a list of the running subagents. The chosen subagent stops with the subagents that it started. See [Subagents](configuration.md#subagents).
- `tui:restart` (`ctrl+shift+r`)
- `tui:suspend` (`ctrl+z`)
- `tui:copy_to_prompt` (`ctrl+y`): available while transcript text is selected. Quotes the selected text at the cursor on its own lines, followed by a blank line. Selected Markdown copies as source by default (`{ as = "source" }`). Use `{ as = "rendered" }` to copy text as displayed:

```lua
jig.bind("ctrl+y", "tui:copy_to_prompt", { as = "rendered" })
```

### Core actions

Core actions are available only in specific states:

- `interrupt`: available during an active run or while the function of an extension action runs. Stops both.
- `recall`: available while prompts are queued. Returns queued prompts to the editor while the run continues.
- `compact`: available while idle with a usable model. Unbound by default. Accepts `{ instructions = "..." }` to guide the summary:

```lua
jig.bind("ctrl+k", "compact", { instructions = "Keep the test names." })
```

See [Compaction](configuration.md#compaction).

### Tool actions

A running tool can expose actions named `<tool>.<action>`, such as `bash.stop` and `bash.background`.

### Extension actions

Use `jig.action` to register named actions from Lua. Registered actions appear in the command palette and `jig.actions`. You can also bind them with `jig.bind`:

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
jig.bind("f5", "git.status")
```

- `name` must be non-empty, cannot contain `:`, cannot have empty `.` segments, and cannot reuse built-in core action names (`interrupt`, `recall`, `compact`).
- `label` is shown in the command palette. `description` is optional.
- `execute(ctx, args)` runs asynchronously: the editor and other keys stay responsive while it runs. `interrupt` stops it.
- Registering an existing name replaces its label, description, and function.

## Trigger actions from Lua

`jig.actions` is a read-only nested table of currently available core, tool, and extension actions. Each leaf entry contains `name`, `label`, `description` (when set), `key` (the newest bound key, or `nil`), and `trigger()`.

```lua
local background = jig.actions.bash and jig.actions.bash.background
if background then
  print(background.key, background.label)
  background.trigger()
end
```

`trigger()` takes no arguments and returns `false` if the action is no longer available when invoked.
