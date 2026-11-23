# Keys and actions

## Bind keys

Use `jig.bind`, `jig.unbind`, and `jig.bindings` to manage key bindings.

```lua
jig.bind("ctrl+g", "interrupt")
jig.bind("ctrl+s", "tui:submit")
jig.bind("f5", function(_, args) jig.notify("hello " .. args.who) end, { who = "you" })
jig.unbind("esc")
jig.unbind("ctrl+c", "interrupt")
```

A key specification joins modifiers and one base key with `+`, such as `ctrl+shift+r`, `alt+b`, `esc`, `enter`, `pageup`, or `f1`. Case and modifier order do not matter.

- Modifiers: `ctrl` (`control`), `alt` (`opt`, `option`), `shift`, `super` (`cmd`, `command`, `meta`, `win`).
- Named base keys: `esc` (`escape`), `enter` (`return`), `tab`, `space`, `backspace`, `delete`, `insert`, `left`, `right`, `up`, `down`, `home`, `end`, `pageup`, `pagedown`, `f1`–`f12`. Any other single printable character is also valid, except `+`.

A key can have multiple bindings. When a key is pressed, Jig runs the newest binding whose action is currently available. For example, `ctrl+c` stops an active run, clears a non-empty editor when idle, or quits when the editor is empty. Unhandled keys go to the editor.

A new binding does not replace an older binding of the same key. The older binding still runs when the action of the new one is not available. For example, after `jig.bind("ctrl+l", "compact")`, `ctrl+l` compacts when idle. During a run, `compact` is not available, so `ctrl+l` opens the model picker of its default binding. To replace a binding, unbind the key first:

```lua
jig.unbind("ctrl+l")
jig.bind("ctrl+l", "compact")
```

Function bindings always handle their key and receive `(ctx, args)`. The optional `args` table must be JSON-encodable. Jig clones it on each call. Jig does not wait for the function: the editor and other keys keep working while it runs, and `interrupt` stops it.

`jig.unbind(key)` removes all bindings for `key`. `jig.unbind(key, action)` removes only bindings to the named string `action`. To remove a function binding, omit `action`. A UI that attaches later does not bind the removed key, or the key to the removed action, either.

`jig.bindings()` returns a list of `{ key, action, args? }` tables, oldest first (defaults first, newest last). The default keys of a UI are in the list once the UI attaches:

```lua
for _, binding in ipairs(jig.bindings()) do
  print(binding.key, binding.action)
end
```

## Actions

### UI actions

Each UI has its own actions, which it runs itself. Bind one as `<ui>:<action>`, such as `tui:submit`. When a UI attaches, it names its actions and their default keys. Jig binds those keys before the bindings of `init.lua`, so a binding of `init.lua` is tried first. A binding to an action that the UI does not have emits a notice when the UI attaches.

`jig.unbind` removes a default key of a UI too, although the UI attaches after `init.lua` runs:

```lua
jig.unbind("ctrl+z")
jig.unbind("ctrl+c", "tui:quit")
```

The TUI has these actions, with their default keys:

- `tui:submit` (`enter`)
- `tui:newline` (`shift+enter`, `alt+enter`)
- `tui:clear_prompt`, `tui:quit` (`ctrl+c`)
- `tui:page_up`, `tui:page_down` (`pageup`, `pagedown`)
- `tui:toggle_expanded` (`ctrl+o`), `tui:toggle_thinking` (`shift+tab`)
- `tui:cycle_model` (`ctrl+p`), `tui:cycle_level` (`ctrl+t`), `tui:pick_model` (`ctrl+l`)
- `tui:restart` (`ctrl+shift+r`)
- `tui:suspend` (`ctrl+z`)

### Core actions

Core actions are available only in specific states:

- `interrupt`: available while a run is active or a function bound to a key runs. Stops both.
- `recall`: available while prompts are queued. Returns queued prompts to the editor while the run continues.
- `compact`: available while idle with a usable model. Unbound by default. Accepts `{ instructions = "..." }` to guide the summary:

```lua
jig.bind("ctrl+k", "compact", { instructions = "Keep the test names." })
```

See [Compaction](configuration.md#compaction).

### Tool actions

A running tool can expose actions named `<tool>.<action>`, such as `bash.stop` and `bash.background`.

## Trigger actions from Lua

`jig.actions` is a read-only nested table of core and tool actions that can run now. Each leaf entry contains `name`, `label`, `key` (the newest bound key, or `nil`), and `trigger()`.

```lua
local background = jig.actions.bash and jig.actions.bash.background
if background then
  print(background.key, background.label)
  background.trigger()
end
```

`trigger()` takes no arguments and returns `false` if the action is no longer available when invoked.
