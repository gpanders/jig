# Keys and actions

## Bind keys

Use `jig.bind`, `jig.unbind`, and `jig.bindings` to manage key bindings.

```lua
jig.bind("ctrl+g", "interrupt")
jig.bind("f5", function(_, args) jig.notify("hello " .. args.who) end, { who = "you" })
jig.unbind("ctrl+p")
jig.unbind("ctrl+c", "quit")
```

A key specification joins modifiers and one base key with `+`, such as `ctrl+shift+r`, `alt+b`, `esc`, `enter`, `pageup`, or `f1`. Case and modifier order do not matter.

- Modifiers: `ctrl` (`control`), `alt` (`opt`, `option`), `shift`, `super` (`cmd`, `command`, `meta`, `win`).
- Named base keys: `esc` (`escape`), `enter` (`return`), `tab`, `space`, `backspace`, `delete`, `insert`, `left`, `right`, `up`, `down`, `home`, `end`, `pageup`, `pagedown`, `f1`–`f12`. Any other single printable character is also valid, except `+`.

A key can have multiple bindings. When a key is pressed, Jig runs the newest binding whose action is currently available. For example, `ctrl+c` stops an active run, clears a non-empty editor when idle, or quits when the editor is empty. Unhandled keys go to the editor.

Function bindings always handle their key and receive `(ctx, args)`. The optional `args` table must be JSON-encodable. Jig clones it on each call.

`jig.unbind(key)` removes all bindings for `key`. `jig.unbind(key, action)` removes only bindings to the named string `action`. To remove a function binding, omit `action`.

`jig.bindings()` returns a list of `{ key, action, args? }` tables, oldest first (defaults first, newest last):

```lua
for _, binding in ipairs(jig.bindings()) do
  print(binding.key, binding.action)
end
```

## Actions

### UI actions

The UI handles these actions directly:

- `submit`
- `newline`
- `clear_prompt`
- `quit`
- `page_up`, `page_down`
- `toggle_expanded`, `toggle_thinking`
- `cycle_model`, `cycle_level`, `pick_model`
- `restart`
- `suspend`

### Core actions

Core actions are available only in specific states:

- `interrupt`: available while a run is active.
- `recall`: available while prompts are queued. Returns queued prompts to the editor while the run continues.
- `compact`: available while idle with a usable model. Unbound by default. Accepts `{ instructions = "..." }` to guide what the summary keeps:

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
