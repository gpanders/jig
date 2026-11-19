# Keys and actions

## Bind a key

```lua
jig.bind("ctrl+g", "interrupt")
jig.bind("f5", function(_, args) jig.notify("hello " .. args.who) end, { who = "you" })
jig.unbind("ctrl+p")                -- every binding of the key
jig.unbind("ctrl+c", "quit")        -- only this one
```

A key is modifiers and one key joined by `+`: `ctrl+shift+r`, `alt+b`, `esc`, `enter`, `pageup`, `f1`. Case and order do not matter.

A key can have many bindings. The newest one whose action can run now gets the key. That is how `ctrl+c` stops a run, else clears the prompt, else quits. A key that no binding takes goes to the prompt.

```lua
for _, binding in ipairs(jig.bindings()) do
  print(binding.key, binding.action)
end
```

## Actions

The UI runs these itself: `submit`, `newline`, `clear_prompt`, `quit`, `page_up`, `page_down`, `toggle_expanded`, `toggle_thinking`, `cycle_model`, `cycle_level`, `pick_model`, `restart`.

These run only at times:

- `interrupt`, while a run goes on.
- `recall` (`alt+up`), while prompts are queued. It gives them back to the editor, and the run goes on.
- `compact`, while no run goes on and a model can be used. It takes what the summary must keep as `instructions`: `jig.bind("ctrl+k", "compact", { instructions = "Keep the test names." })`. See [compaction](configuration.md#compaction).
- The actions of a running tool call, named after the tool: `bash.stop`, `bash.background`.

`jig.actions` lists the ones that can run now:

```lua
local background = jig.actions.bash and jig.actions.bash.background
if background then
  print(background.key, background.label)   -- alt+b   run in background
  background.trigger()
end
```

`trigger()` returns false when the action ended before it ran.
