# Tools and hooks

Add tools and hooks in `init.lua` and the modules it loads. To change them, restart jig.

## A tool

```lua
jig.tool {
  name = "now",
  description = "The local date and time.",
  execute = function()
    return os.date("%Y-%m-%dT%H:%M:%S")
  end,
}
```

The model sees `description`. What `execute` returns is what the model reads. To fail, it returns nil and a message, as `io.open` does. An error is a failed result too, with a traceback, for a tool that broke.

## Arguments

`parameters` is a JSON schema. `execute` gets a context, then the arguments as a table.

```lua
jig.tool {
  name = "greet",
  description = "Say hello to someone.",
  parameters = {
    type = "object",
    properties = { name = { type = "string" } },
    required = { "name" },
  },
  execute = function(_, args)
    return "hello, " .. args.name
  end,
}
```

## The context

Every function that jig calls, except `catalog.parse`, gets a context first, then one value with what the call is about, such as the arguments of a tool or the result of a hook. The context has `ctx.now` in Unix seconds, `ctx.cwd` and `ctx.session`, which is nil while init.lua runs. The context of a tool and of its render functions also has `ctx.tools`, and a tool's context has `ctx.activity`. Name it `_` when you do not use it.

## How a call looks

```lua
render_call = function(_, args) return args.name or "" end,          -- after the tool's name
render_result = function(_, result) return "greeted", result.text end, -- a summary, then the full text
```

Both can return a second value, which shows once the call is open:

```lua
render_call = function(_, args) return "a query", args.sql end,
```

Each value is a string, a span or a list of spans, styled as in [UI](ui.md). A string summary of `render_result` is muted.

`examples/tools/described_bash.lua` has bash show a description of each command, and the command once open.

The UI shows only the values that they return:

- If the second value is nil, the open call shows no more text. The TUI then shows a long first value of `render_call` in full.
- If the first value of `render_result` is nil, the call shows no summary.
- If the first value of `render_call` is nil, the UI hides the call, its result and the calls of the subagent that the call starts. The model, the hooks and the session file still get them.

To show a call that has no `name` argument, return `args.name or ""`, not `args.name`. To hide every call:

```lua
render_call = function() end,
```

If a tool has no `render_call`, the UI shows the raw arguments. If a tool has no `render_result`, the open call shows the result text. If the tool replaced a different tool, the UI uses the functions of that tool in their place. If a render function raises an error, jig shows the call as if the tool had no such function, and tells the user.

## Failures and details

`execute` returns the text, the message of a failure, and details: `text`, `nil, message` or `text, nil, details`. The model does not see the details. They can be any value that `jig.json.encode` takes, and `render_result` gets them back through JSON as `result.details`, or nil when there are none.

```lua
execute = function(_, args)
  local rows, err = query(args.sql)
  if not rows then return nil, err end
  return format(rows), nil, { count = #rows }
end,
render_result = function(_, result) return result.details.count .. " rows", result.text end,
```

## Guidelines for the model

`prompt` is a list of guidelines, each a line of Markdown that the system prompt shows as a bullet while the tool exists.

```lua
prompt = { "Use `greet` only when the user asks you to say hello." },
```

## Built-in file tools

`write` and `edit` replace a file in one step, so a failed write leaves the old file whole. A symlink stays a symlink, and the file keeps its permissions. They refuse a directory, a read-only file and a file with more than one hard link.

When a file that the model read changes or goes away, the next call result ends with a note that names the file, so that the model reads it again before it edits it. The model's own `write` and `edit` calls, also those through `ctx.tools`, are not changes.

## Run other tools

`ctx.tools` has the tools that the call may use, by name, each with `execute`, `render_call` and `render_result`. In a subagent limited to `read`, `ctx.tools.bash` is nil.

`ctx.tools.read.execute(args)` runs `read` and returns what `execute` does: `text, nil, details`, or `nil, message, details` when the tool fails. It does not raise an error, so `assert(ctx.tools.read.execute(args))` raises one when you want that. The call runs through the hooks, and a UI does not show it. It raises an error in a render function.

`ctx.tools.read.render_call(args)` and `ctx.tools.read.render_result({ text = text, details = details })` return what `read` shows, as lists of spans that you can extend, with nil for a value that shows nothing. A tool without its own gives the raw arguments, and the text once the call is open.

A tool that returns what a call of `ctx.tools` returned, as `return ctx.tools.read.execute(args)` does, passes on the images of that result, such as a screenshot that `read` gives.

The details of the built-in tools:

| Tool | Details |
| --- | --- |
| `read` | `content`, the lines without their numbers, `offset`, `last` and `truncated`. For an image, `media_type` and `bytes`. |
| `write` | `path` and `bytes`. |
| `edit` | `path`, `added` and `removed` lines, and `hunks`, each `{ line, old, new }`. |
| `bash`, `job` | `output`, `code`, `killed` (`"aborted"`, `"stopped"` or `"timed_out"`) and `elapsed` seconds. For a job, `job`, `running` and `signal`. |

## Say what the agent does

`ctx.activity("Reading the tests")` shows the text in place of "Working" until the run ends, also in the program status of the terminal. It does nothing in a subagent.

## Replace a built-in tool

A tool with the name of an earlier one takes its place. Its own name in `ctx.tools` is the old one: `execute` runs it as part of the same call, so the hooks do not run for it again, and the render functions show what it shows. `jig.tools.bash` describes the tool registered as `bash` now, with `name`, `description`, `prompt`, `parameters` and `actions`, or is nil. Each access gives fresh tables, so you can extend the schema and the prompt. Pass `actions` on, so the keys that stop the command or move it to the background still work.

```lua
local bash = jig.tools.bash
local parameters = bash.parameters
parameters.properties.reason = { type = "string", description = "Why the command runs." }
table.insert(bash.prompt, "Give each bash command a short `reason`.")
jig.tool {
  name = "bash",
  description = bash.description,
  prompt = bash.prompt,
  parameters = parameters,
  actions = bash.actions,
  execute = function(ctx, args)
    args.reason = nil
    return ctx.tools.bash.execute(args)
  end,
  render_call = function(ctx, args)
    local summary, expanded = ctx.tools.bash.render_call(args)
    table.insert(summary, { "  " .. (args.reason or ""), { role = "muted" } })
    return summary, expanded
  end,
}
```

Without `render_call`, the new `bash` would show calls as the old one does, and it shows results so.

## Hooks

```lua
-- Refuse a command before it runs. A string you return is why.
jig.on("tool_call", function(_, call)
  local command = call.name == "bash" and call.args and call.args.command
  if type(command) == "string" and command:find("git push", 1, true) then
    return "pushing is for the user"
  end
end)

-- Ask before every write.
jig.on("tool_call", function(_, call)
  local path = call.name == "write" and call.args and call.args.path
  if type(path) ~= "string" then return end
  return jig.ui.confirm("Write " .. path .. "?", function(_, yes)
    if not yes then return "the user said no" end
  end)
end)

-- Change a result before the model reads it. result.call is the call.
jig.on("tool_result", function(_, result)
  return (result.text:gsub("sk%-%w+", "[key]"))
end)

-- Add to one request without changing the conversation.
jig.on("before_request", function(_, prompt)
  return { system = prompt.system .. "\n\nToday is " .. os.date("%A") .. "." }
end)

-- Run when a prompt ends.
jig.on("run_end", function()
  jig.notify("done")
end)
```

`ui_attach` changes the options of a UI, as [The UI](ui.md#options) shows.

Hooks run in the order you add them. A hook that fails shows a notice. A failed `tool_call` hook blocks the call, and a failed `tool_result` hook withholds the result. Other hooks that fail change nothing. A dialog that a `tool_call` hook returns blocks the call when the user cancels it.

## Show a line to the user

```lua
jig.notify("tests passed")
jig.notify("tests failed", "error")
```

## JSON

```lua
local text = jig.json.encode({ a = 1 })
local value = jig.json.decode('{"a":1}')
local empty = jig.json.encode(jig.json.array())   -- []
```

More in `examples/tools` and `examples/hooks`.
