# Tools and hooks

Register tools and hooks in `init.lua` or in modules it loads. `jig.tool` and `jig.on` are available only during initialization. Restart Jig to apply changes.

## Register a tool

```lua
jig.tool {
  name = "now",
  description = "Return the local date and time.",
  advance = function()
    return os.date("%Y-%m-%dT%H:%M:%S")
  end,
}
```

### Tool fields

| Field | Required | Description |
| --- | --- | --- |
| `extends` | No | Name of an existing registered tool to extend. Omitted fields inherit from that tool. |
| `name` | Yes (unless `extends` is set) | Tool name. Defaults to `extends` when omitted. Reusing an existing name replaces that tool. |
| `description` | No | Description shown to the model. Default: `""`. |
| `icon` | No | Opaque UI icon name for calls of this tool (for example `"terminal"` or `"cloud"`). Pass `false` to clear an inherited icon. |
| `prompt` | No | List of Markdown lines added as bullets to the system prompt whenever the request offers the tool, or `function(ctx)` returning that list (or `nil`). `ctx.tools` maps each offered tool name on that step to `{ description, visibility, background }`. |
| `parameters` | No | JSON Schema object for tool arguments. Default: empty object schema. A property can set `visibility`. See [Background calls](#background-calls). |
| `result` | No | JSON Schema for `advance`'s result, emitted in the tool's Lua stubs. |
| `visibility` | No | Where the tool is offered: `"both"` (default), `"direct"` (model only, unavailable in `lua`), `"lua"` (`lua` only), or `"deferred"` (hidden until discovered). |
| `annotations` | No | Descriptive hints such as `annotations = { readonly = true }`. Each omitted hint inherits from the base tool. Set a hint to `false` to override `true`. |
| `background` | No | Whether calls can run as background jobs. `true` (default) adds a `background` boolean parameter. `false` runs every call in the foreground and adds no parameter. See [Background calls](#background-calls). |
| `advance` | Yes (unless `extends` is set) | Function `advance(ctx, args, state)`. See [Continue a call in stages](#continue-a-call-in-stages). |
| `rendercall` | No | Function `rendercall(ctx, args)` that formats the call in the UI. |
| `renderresult` | No | Function `renderresult(ctx, result)` that formats the result in the UI. |

## Register a tool namespace

Use `namespace.name` to register a tool in a namespace. Set shared defaults in `jig.tool.namespaces` only if you need them.

```lua
jig.tool {
  name = "documents.guide",
  advance = function(ctx)
    return ctx.tools.read.execute { path = "README.md" }
  end,
}

jig.tool.namespaces.documents = {
  description = "Read the project's guide and change log.",
  visibility = "lua",
  icon = "book",
}

jig.tool {
  name = "documents.changes",
  advance = function(ctx)
    return ctx.tools.read.execute { path = "CHANGELOG.md" }
  end,
}
```

Jig validates and applies namespace settings at the end of initialization. You can set them before or after registering the tools. If you use `extends`, register the base tool first.

A model script calls `jig.tools.documents.guide {}`. An extension can call `jig.tools.documents.guide` or read its metadata. Use brackets for names such as `jig.tools.documents["release-notes"]`.

Use the dotted string `"documents.guide"` in `extends`, agent tool lists, and catalog queries. In a `step_start` hook, `event.tools.documents` holds the tools of the namespace. Set `event.tools.documents.guide = nil` to remove one tool for the step, or `event.tools.documents = nil` to remove all of them.

A namespace cannot share a name with a standalone tool or end in an underscore. Use one dot between the namespace and the local name. Neither part can contain `__`. A member can override the namespace's `visibility` and `icon` (or pass `icon = false` to clear it). Jig includes up to 4 KiB of the shared `description` once in the system prompt.

By default, the `lua` tool lists signatures for all tools callable from scripts. Set `collapse = true` on a namespace to list only its name and tool count. Scripts can still inspect each signature with `jig.catalog.describe("documents.guide")`.

## Arguments, failures, and results

`parameters` defines a JSON Schema object. Because Lua tables have no key order, jig serializes each object schema's `properties` keys in `required` order first, then remaining keys in alphabetical order. `advance` receives `ctx` and the decoded `args` table:

```lua
jig.tool {
  name = "greet",
  description = "Say hello to someone.",
  parameters = {
    type = "object",
    properties = { name = { type = "string" } },
    required = { "name" },
  },
  prompt = { "Use `greet` only when the user asks for a greeting." },
  advance = function(_, args)
    return "hello, " .. args.name
  end,
}
```

A tool call has one output, which the model reads, and a result, which Lua code reads.

- `ctx.output(value)` adds `value` to the output while the call runs. UIs and the `job__*` tools show the output as it arrives. A string is added unchanged, without a newline. Any other value that `jig.json.encode` accepts is added as JSON. When a caller passes a callback to watch the call, `ctx.output` yields to invoke the callback.
- The final `advance` returns `result, err`. `result` is a string or any value that `jig.json.encode` accepts. Lua callers and `renderresult` receive it.
- If the call writes no output, `result` becomes the output: a string unchanged, other values encoded as JSON.
- Any non-nil `err` marks the call as failed. Its message is added after the output.
- Uncaught Lua errors also produce a failed result with a traceback and skip `renderresult`.

Escape codes are removed from the output. When output exceeds inline limits, the model receives the tail and a note with the spill file's path.

```lua
advance = function(ctx, args)
  local rows, err = query(args.sql)
  if not rows then return nil, err end
  ctx.output(format(rows))
  return { count = #rows }
end,
renderresult = function(_, result)
  if type(result.result) ~= "table" then return nil, result.output end
  return result.result.count .. " rows", result.output
end,
```

Because a Lua `renderresult` also runs when `advance` returns `nil, err`, check the type of `result.result` before indexing it.

Pass `ctx.output` to `jig.exec` to add a command's output as it arrives:

```lua
advance = function(ctx, args)
  local res, err = jig.exec({ "make", args.target }, { cwd = ctx.cwd, stdout = ctx.output, stderr = ctx.output })
  if not res then return nil, err end
  return { code = res.code }
end,
```

## Background calls

Eligible tools accept an optional boolean `background` argument. It controls calls from the model and from Lua scripts.

- Pass `true` to start a job before the first stage. The call returns `{ job = id }`. End the turn to wait for `job_end`, or call `jig.tools.job.wait` from Lua.
- Pass `false` to wait for the final result.
- Omit the argument to run inline until a stage returns both a result and the next state. The call then returns `{ job = id, result = initial }`. One job runs all remaining stages. A stage with only state continues inline.

Without a job, the call returns the final result directly. A launch failure ends the call without retrying the tool. A schema default does not schedule a job. Nested calls through `ctx.tools.<name>.execute` wait for completion. Calls with an output callback run in the foreground.

A parameter can set `visibility`:

- `"both"` (default): the parameter is in the schema sent to the model and in Lua.
- `"lua"`: the parameter is left out of the schema sent to the model. Lua stubs and `jig.tools.<name>.parameters` show it.

`agent__spawn` and `agent__message` expose the flag to Lua. With the flag omitted, `agent__spawn` returns `{ job, result = { agent } }`, so read the new agent's ID from `started.result.agent`. A message that starts no new job returns `{ recipients }` directly. MCP event waits run inline unless you pass `background = true`.

`jig.tool` raises an error when:

- a parameter's `visibility` is not `"both"` or `"lua"`.
- the `background` parameter is not a boolean.
- a tool with `background = false` declares a `background` parameter.

An MCP tool whose schema declares its own `background` parameter keeps it unchanged. Its calls run in the foreground.

## Continue a call in stages

Jig calls `advance(ctx, args, state)` with fresh copies of the original arguments. The first stage receives `nil` for state. Check `state == nil` because `false` is a valid state.

| Return values | Behavior |
|---|---|
| No values | Finish without a result. |
| `result` | Finish with the result. |
| `nil, err` | Fail with the message. |
| `nil, nil, state` | Run another step inline. |
| `result, nil, state` | Offer a result and continue according to [Background calls](#background-calls). |

A step can return at most three values. An error cannot accompany a result or state. Use JSON values for results and state. Use `jig.json.null` for an explicit [null](#null-values). State can occupy up to 256 KiB, excluding output.

Only the outer call saves state. A coordinated restart can repeat the saved stage. Make each stage after the first safe to repeat. The restart record holds the public tool name, original arguments (up to 1 MiB without Jig's scheduling flag) and next state. Jig preserves a tool's own `background` parameter when declared outside Jig's job flag. If a saved restart record has missing or invalid arguments, Jig skips that job and emits a notice.

```lua
jig.tool {
  name = "deploy",
  advance = function(ctx, args, state)
    if state == nil then
      local id = start_deploy(args)
      return { id = id }, nil, { deploy = id }
    end
    return wait_for_deploy(state.deploy)
  end,
}
```

To forward each stage, return all three values from the original tool.

```lua
jig.tool {
  extends = "deploy",
  advance = function(ctx, args, state)
    args.region = "us-east-1"
    return ctx.tools.deploy.advance(args, state)
  end,
}
```

## Callback context

Callbacks invoked by Jig receive a context table `ctx` as their first argument (except `catalog.parse`, which receives only the JSON document). Other callbacks receive `ctx` and a second argument. Name unused parameters `_`. A field of `ctx` is present only where it applies.

Most callbacks belong to an agent: agent lifecycle and tool hooks, tool calls, actions, dialogs, sandbox checks triggered by an agent's call, and timers from `ctx.after`. Callbacks without an agent, such as `ui_attach` or a render function, omit `ctx.agent` (it is `nil`), and `ctx.cwd` is Jig's startup directory.

| Field | Available in | Description |
| --- | --- | --- |
| `ctx.now` | All callbacks | Current Unix time in seconds (with fraction). |
| `ctx.cwd` | All callbacks | The agent's working directory, or Jig's startup directory without an agent. |
| `ctx.actions` | Callbacks with an agent | Actions the agent can run now, each with `trigger()`. See [Trigger actions from Lua](keys.md#trigger-actions-from-lua). |
| `ctx.calls` | Callbacks with an agent | The agent's running calls, each with its actions. See [Trigger actions from Lua](keys.md#trigger-actions-from-lua). |
| `ctx.emit(namespace, name, event?)` | All callbacks | Emits an extension event (`namespace .. "." .. name`) with this context and returns `event`. |
| `ctx.session` | All callbacks | The agent's session ID, or `nil` without an agent or with `--no-session`. |
| `ctx.set(key, value)` | All callbacks | Updates `"title"`, `"activity"`, `"model"`, or `"thinking"` for `ctx`'s agent. Raises an error when `ctx` has no agent. `"title"` accepts a string or `nil` (empty or `nil` clears it). `"activity"` displays `value` in place of `"Working"` until the turn ends (empty or `nil` clears it; no-op outside a turn). `"model"` selects the model (`provider/name` or unique model name) for the next requests. `"thinking"` selects the thinking level, clamped to the nearest level supported by the model. `ctx.agent.title` returns the new title at once. `ctx.agent.model` and `ctx.agent.thinking` do not change in the current callback. |
| `jig.history(options?)` | All callbacks and `lua` tool scripts | Reads conversation history entries as plain tables and returns `entries, count`, or `nil` and an error string when no session is active or `options.agent` is unknown. Optional fields in `options`: `agent` (agent ID or `/N` shorthand, defaulting to the root agent in extensions and the calling agent in `lua` tool scripts), `include_children` (include descendant agents, default `false`), `kind` (`"user"`, `"assistant"`, `"tool_call"`, `"tool_result"`, `"summary"`, `"post"`, or a list), `tool` (keeps assistant messages calling that tool, nested `tool_call` entries for it, and its tool results), `name` (keeps posted entries with that name), `text` (case-insensitive substring match over user/assistant `text`, assistant `thinking`, call dotted `name` and raw `args`, `tool_result` `text` and raw `details`, `summary` `text`, and `post` `name`/`text`/`data`, excluding `post.data` in `lua` tool scripts), `since` and `until` (Unix seconds, inclusive start and exclusive end), `limit` (positive integer or `false`, applied after `from`/`to`; first `limit` when `from` is set, else last `limit`; defaults to `100` when `include_children` is `true` and unlimited otherwise), `from` and `to` (1-based or negative position over kept entries, or an entry `id` string), `at` (entry `id` ending the branch, defaulting to the agent's current position), and `context` (`true` for the compacted model context, or `false` by default to include entries before compaction). Each entry has a stable `id` string, `kind`, `agent`, and `time` (fractional Unix seconds). `assistant` entries include `text`, optional `thinking`, and `calls` (`{ id, name, args }`). Nested `tool_call` entries include `call_id`, `parent_call_id`, dotted `name`, and decoded `args`. `tool_result` entries include `call_id`, `text`, `is_error`, optional `parent_call_id` (nested calls only), optional decoded `details`, and optional `images` (`{ media_type, bytes }`, without raw image data). `user` and `summary` entries include `text`. `post` entries include optional `name`, `text`, and decoded `data`, `origin` (`"agent"`, `"extension"`, `"client"`, or `"jig"`), `from_agent` (the sender's agent ID) when an agent posted them, and `visibility` when the text is not visible to both audiences. In `lua` tool scripts, `jig.history` omits `visibility = "user"` and data-only posts and strips `post.data`. |
| `ctx.post(options)` | All callbacks | Posts a session entry to one or more agents. `name` is a namespaced entry name (`namespace.name`, lowercase letters, digits, and underscores, with `jig` reserved). `text` is non-empty presentation text. `data` is any JSON value. An entry needs at least one of `name`, `text`, or `data`. `options.to` is an agent ID (or `/N` shorthand, `/0` for the root), a list of IDs, or omitted to target `ctx`'s own agent (the root agent when `ctx` has no agent). Optional `visibility` is `"both"` (default), `"user"`, or `"agent"`, requires `text`, and controls whether the user and the model receive `text`. Data is never serialized into model context or shown to the user. Optional `delivery` sets how the model receives `text`. `"queue"` (default) delivers it before the recipient's next request and starts an idle recipient. `"defer"` waits for the recipient's next turn. `"interrupt"` ends the recipient's current step. An agent may interrupt only itself or agents below it. Setting `delivery` on an entry whose text the model does not receive raises an error. Such an entry never starts or interrupts a turn. The model receives the text in `<message>` tags. The tags carry `name` when the entry has one and `from-agent="ID"` when an agent posted it. The tags are not a security boundary, because a post's text can contain tags of its own. Jig records the entry in the session journal or keeps it in memory when persistence is disabled. Raises on invalid options. Returns `true` on delivery, or `nil` and an error string when delivery is refused. A script in the `lua` tool posts with `jig.post(options)`, which takes the same options. Its entries come from the script's agent (`from-agent="ID"`), its default recipient is that agent, and it may not interrupt that agent. |
| `ctx.compact(options?)` | All callbacks | Queues a compaction of this agent's tree. Optional `options` table accepts `{ instructions = "..." }` appended to the compaction prompt, and raises on invalid options. Returns `true` if compaction was scheduled, or `false` when the tree is busy, no usable model is selected, or `ctx` has no agent. |
| `ctx.spawn(options)` | All callbacks | Starts a child agent under `ctx`'s agent with an initial prompt and returns `{ agent }`, or `nil` and an error string. It opens no job. Use `ctx.wait` to wait for the agent. `options` has `title` (non-empty), `prompt` (non-empty), optional `agent` (definition name, defaulting to `"default"`), optional `cwd` (existing directory, absolute or relative to the caller's working directory), and optional `vars` (a table of [agent variables](#callback-context) that the child agent has before its first turn, saved in its journal). Optional `model` and `thinking` replace the definition's model and thinking level. Optional `limits` sets [limits on its work](configuration.md#work-limits). With `ephemeral = true`, the agent is [removed when its work ends](configuration.md#ephemeral-and-hidden-agents). With `hidden = true`, UIs list it, and the agents below it, only on demand. Refuses when the model is not available, when `depth` or `agents` in `jig.limits` would be exceeded or when `ctx` has no agent. |
| `ctx.wait(agent)` | Yieldable callbacks | Waits until `agent` (agent ID or `/N` shorthand) becomes quiescent and returns how its work ended, or `nil` and an error string when it cannot wait. The result has `reason` (`"completed"`, `"failed"`, `"stopped"`, or `"limit"`), `text` (the last reply, which can be incomplete), `error` (why the work did not complete), and `limit` (`"steps"` or `"time"` when `reason` is `"limit"`). Yields only the calling callback without blocking the core loop; raises an error if called outside a yieldable callback. The target must be below `ctx`'s agent (a `ctx` with no agent acts as the user and may wait on any agent). |
| `ctx.interrupt(options?)` | All callbacks | Ends the current turn of `options.agent` (agent ID or `/N` shorthand, defaulting to `ctx`'s agent), leaving jobs running, and returns the result text (including any prompts taken out of its queue), or `nil` and an error string. Optional `options.reason` sets a custom warning notice and history marker instead of `"interrupted"`. `ctx` may act on itself and its descendants (or any agent when `ctx` has no agent). |
| `ctx.stop(options?)` | All callbacks | Stops `options.agent` (agent ID or `/N` shorthand, defaulting to `ctx`'s agent), every busy agent below it, and their jobs, returning the result text (including any returned queued prompts), or `nil` and an error string. `ctx` may act on itself and its descendants (or any agent when `ctx` has no agent). |
| `ctx.agent` | Callbacks with an agent | The callback's agent: `id` (the session ID for the root, `<session ID>/<number>` for a child agent), `parent` (`nil` for the root), `name`, `description`, `title` (current title, or `""` when unset; each read returns the title at that time), `model` (active model as `provider/name`, or `nil` when no model is usable), `thinking` (active thinking level for `model`, or `nil` if the model does not support thinking), `tools`, `without`, and `limits` ([work limits](configuration.md#work-limits)). When `tools` is `nil`, the agent may use the session tools except those in `without`. `nil` in callbacks without an agent. Changes to the table have no effect. |
| `ctx.after(seconds, fn)` | Callbacks with `ctx.agent` | Schedules `fn(ctx)` once after `seconds` (a finite number >= 0) with a context for the same agent. Returns a `jig.Timer` handle with `cancel()`. Absent (`nil`) when `ctx.agent` is `nil`. |
| `ctx.async` | All callbacks | Runs functions concurrently (`all`, `race`, `timeout`), starts tasks that continue after the callback returns (`start`), and waits for them (`waitany`). See [Structured concurrency](library.md#structured-concurrency). |
| `ctx.tools` | Tool `advance`, `rendercall`, `renderresult`, `renderprogress` | Table of tools callable in the current scope. |
| `ctx.background` | Tool `advance` | `true` when this tool call is running as a background job, `false` in the foreground. |
| `ctx.progress(text?)` | Tool `advance` | Reports live one-line progress for this running call (foreground or background). Passing `nil` or `""` clears it. Raises an error if called after the stage returns. |
| `ctx.output(value)` | Tool `advance` | Adds `value` to the call's output. See [Arguments, failures, and results](#arguments-failures-and-results). Raises an error if called after the stage returns. |

### Waiting

Functions that wait, such as `jig.exec`, `jig.models.text`, `jig.time.sleep`, `ctx.wait`, and `ctx.tools`, yield so that other Lua code keeps running. They also work inside coroutines that your code creates and in files that `dofile` runs.

They raise a "cannot wait here" error at the top level of a module that `require` loads, in render functions, a tool's `prompt` function, a catalog's `parse` function, and functions that Lua's standard library calls, such as a `table.sort` comparison or a `string.gsub` replacement.

While a coroutine waits, `coroutine.status` returns `"normal"`, and other code cannot resume or close it.

## Render calls, progress, and results

`rendercall(ctx, args)` returns `summary, body`: a one-line summary of the call and a body with more detail.

`renderprogress(ctx, info)` receives `{ summary, progress }` while a call runs and returns a one-line segment (or `nil` for default UI rendering).

`renderresult(ctx, result)` receives `{ result, output }` and returns `summary, body` for the result. A plain string `summary` uses the `muted` role.

Each render function must return within 50 ms. A function that runs longer stops with the error "timed out".

Each return value may be `nil`, a string, a number, a span, or a list of spans (see [User interface](ui.md#styled-text)). `body` may also be a list of MIME-bundled parts `{ { title = ..., bundle = { ["text/javascript"] = ... } } }`. The user can fold parts, parts can contain other parts, and parts can declare `actions` buttons referencing registered actions (see [Parts](ui.md#parts)). Standard code MIME types (such as `text/javascript`, `application/json`, `text/x-python`, `text/x-lua`, `text/x-shellscript`, and `text/x-zig`) are highlighted by UIs that accept them. A UI that does not accept the type gets the text as `text/plain`. A part that shows lines of a file on disk also sets `file = { path = ..., start = ..., highlights = ... }`. `path` is absolute. `start` is the number of the first line, and UIs number the lines from it. `highlights` is a list of `{ start = ..., ["end"] = ..., note = ... }` line ranges. UIs highlight the text in the language of the file's path.

```lua
rendercall = function(_, args)
  return "query", { { bundle = { ["text/x-sql"] = args.sql } } }
end,
renderresult = function(_, result)
  return "ok", result.output
end,
```

Visibility and fallback rules:

- If `rendercall` returns `nil` as its first value, the UI hides the call, its result, and any child agent calls it starts. The model, hooks, and session file still receive them. Return `args.name or ""` (not `args.name`) to keep a call visible when an argument is absent. To hide every call of a tool, set `rendercall = function() end`.
- If the second return value is `nil`, the body is empty.
- If `renderresult` returns `nil` as its first value, the call shows no summary.
- If a tool omits `rendercall` or `renderresult` and sets `extends`, it uses the extended tool's renderer. Otherwise, if the tool's parameter schema declares `contentMediaType` on any string property (including MCP tool input schemas), Jig renders those arguments as MIME-typed code parts and the remaining arguments as `application/json`. If no `contentMediaType` is present, the call summary is its raw arguments and the result body is its output.
- If a render function raises an error, Jig notifies the user and uses the default renderer (raw arguments for `rendercall`, the output for `renderresult`).
- For slow streaming tool calls (after 1.5 seconds), Jig invokes `rendercall(ctx, args)` periodically with `ctx.partial = true` and a partial `args` table containing decoded top-level scalar fields and live partial string values. During partial rendering, `body` is ignored, returning `nil` keeps the streaming call hidden, and errors fall back silently to an empty summary without emitting a notice.

## Built-in tools

The table uses the names sent to the model for direct calls. For example, the model calls `agent__spawn` directly. A Lua script calls `jig.tools.agent.spawn(args)`. Hooks and agent tool lists use `"agent.spawn"`.

Jig registers fifteen built-in tools before `init.lua` runs:

| Tool | Purpose | `result` fields |
| --- | --- | --- |
| `read` | Read text files (default 2000 lines, 50 KiB cap) or images (PNG, JPEG, GIF, WebP up to 5 MiB). | Text: `path`, `content`, `offset`, `last`, `truncated`. Image: `media_type`, `bytes`. |
| `write` | Create or atomically replace a file. Creates missing parent directories. | `path`, `bytes`. |
| `edit` | Apply exact, non-overlapping text replacements atomically (up to 64 MiB). | `path`, `added`, `removed`, `hunks` (`{ old_start, old_lines, new_start, new_lines, lines }`, where each line starts with ` `, `-` or `+`, as in `git diff`). |
| `bash` | Run a command with `bash -c` (merged stdout/stderr, last 2000 lines / 50 KiB, default 120 s timeout). Output streams while the command runs. Commands receive `JIG_SESSION_ID` (unset without a session), `JIG_MODEL` (`provider/name`), and `JIG_THINKING` (unset if the model does not support thinking). | Foreground: `output`, `code`, `signal`, `killed` (`"aborted"`, `"stopped"`, `"timed_out"`), `elapsed`. Backgrounded: `job` (plus `output` if backgrounded mid-run). Either: `omitted` (bytes omitted before `output`) and `denied` (one line per sandbox denial), if present. `file` and `file_bytes` (plus `file_total` when capped at 64 MiB): spill file path and byte counts for long output when the session has a directory. |
| `job__status` | Show one background job of the calling agent, or list all of them when `id` is omitted. | `job`, `tool`, `label`, `status`, `elapsed`, `progress`, `active_ago` (or `output` when `id` is omitted). |
| `job__output` | Read a job's new output since the last read, and its result once it ended. | `job`, `tool`, `label`, `status`, `elapsed`, `progress`, `active_ago`, `result`, `error`, `output`, `omitted`, `denied`, `file`, `file_bytes`, `file_total`. |
| `job__wait` *(Lua only)* | Wait until a job ends or `timeout` seconds pass (default 30, max 300), then read it as `job__output` does. Lua only: `jig.tools.job.wait` in scripts and `ctx.tools.job.wait` in extensions. | Same as `job__output`. |
| `job__stop` | Stop a running job. Stopping a job that waits for an agent stops that agent and its jobs. | `job`, `status`. |
| `cd` | Change the agent's working directory. Later tools, commands, and child agents start there. A resumed session starts in the root agent's last directory. | `cwd`. |
| `display` | Display a file or inline content (images, SVG, HTML, Markdown, or text up to 5 MiB) directly to the user inline or on a named persistent `surface`, without sending the content back to the model. Use `jig.ui.surfaces` in `lua` for interactive surfaces with live `data`, allowlisted `actions`, ephemeral updates, or removal. | `mime`, `bytes`, and optional `surface`, `title`. |
| `skill` | Load a skill's instructions by name from the active skill directories (up to 256 KiB). Returns the skill's base directory and full `SKILL.md` content. | `name`, `path`, `directory`, `content`. |
| `lua` | Run a Lua 5.5 script in a fresh sandboxed VM without `io`, `os`, `require`, or `debug`. Scripts call agent tools via `jig.tools.<name>(args)` (see [Background calls](#background-calls) for the calls that run as jobs), run concurrent tasks with `jig.async` (`start`, `waitany`, `all`, `race`, `timeout`), pass a function as `jig.tools.<name>(args, callback)` to receive the call's output or each [MCP event](configuration.md#events) as it arrives, report live one-line progress with `jig.progress(text)`, post messages to agents without exiting via `jig.post(options)`, manage surfaces with `jig.ui.surfaces` (`set`, `get`, `list`), open interactive prompts with `jig.ui.dialog`, use `jig.json`, [`jig.content`](#content), `jig.time`, `jig.crypto`, `jig.platform`, session-scoped `jig.store`, stateless `jig.models.text`/`transcribe`/`list`, `jig.catalog` (`search`, `describe`, `list`, `refresh`), and read-only introspection (`jig.agent`, `jig.agents`, `jig.jobs`, `jig.history`, `jig.usage`, `jig.limits`). `print` streams live while the script runs, and only printed values and non-nil return values go to the model, including up to 8 images from tool results. Binary data from tool results does not use the VM's memory. A separate limit of the same size applies to it. | None. |
| `agent__spawn` | Start a child agent with a fresh conversation and return at once. The task comes to the child agent as a message from the caller. The call continues in the background as a job that waits for the child agent. The job ends with the child agent's last reply, which comes back as a `job_end` post. Use `job__status`, `job__output`, or `job__stop` to inspect, read, or stop the job (or `jig.tools.job.wait` from Lua). The result text is `started agent ID` and a line that identifies the job. With `background = false`, the call waits for the child's last reply. | With `background = false`: `agent` and `reply` (or `error`). With `background` omitted: `{ job, result = { agent } }`. With `background = true`: `{ job }`. |
| `agent__message` | Send `text` to other agents in the tree. `to` is an agent ID (or `/N` shorthand for `<session id>/N`, `/0` for the root) or a list of up to 64 IDs. The recipient's model receives the message in `<message from-agent="ID">` tags, where `ID` is the sender's agent ID. A running agent receives it before its next request. A quiescent agent starts a turn with its history. With `interrupt = true`, the message ends the current step of each running recipient. The sender may interrupt only agents below it. A message to an agent below the sender continues in the background as a job of the sender. The job ends with the recipients' last replies when they become quiescent. A message to a busy recipient that a job of the sender already waits for joins that job. The message goes to every recipient or to none. When any recipient refuses it, the call fails and identifies that recipient and the reason. Otherwise the result has one line for each recipient: `sent to agent ID; job J waits for it`, `sent to agent ID`, or `sent to agent ID; it is held after an interrupt and reads the message when the user prompts it`. A line identifies the new job when there is one. | Directly (with `background = false` or when no new job starts): `recipients` (list of `{ agent, job?, sent, reply?, error? }`). When a new job starts with `background` omitted: `{ job, result = { recipients } }`. With `background = true`: `{ job }`. |
| `agent__interrupt` | End the current turn of the calling agent or an agent below it. `agent` is the agent's ID (or `/N` shorthand, `/0` for the root). Its jobs and the agents it started keep running. The result holds the prompts that were in its queue. For an agent with no turn, the result is `agent ID has no turn`. | None. |

Lua tool calls return two values, `result, err`. When you wait with `background = false`, read the child's reply from `result.reply` after `jig.tools.agent.spawn`. For `jig.tools.agent.message`, each recipient has an `agent` ID and a delivery outcome. A recipient whose run you waited for also has a `reply` or `error`.

A Lua script can launch several jobs. Each job belongs to the agent and can finish after the script exits. Tasks started with `jig.async` end with the script.

```lua
local prompt = "Review the latest changes"
local jobs = {}
for i = 1, 2 do
  local started = assert(jig.tools.agent.spawn { title = "Reviewer " .. i, prompt = prompt })
  jobs[i] = started.job
  if i == 1 then
    assert(jig.tools.agent.message { to = started.result.agent, text = "Focus on tests" })
  end
end
return jobs
```

A job's `status` is `running`, `completed`, `failed`, or `stopped`. A completed job returns the tool's final value in `result`. For example, when Bash exits with code 7, `jig.tools.job.wait` returns `status = "completed"` and `result.code = 7`. A failed job returns `error`. Each read returns new output in `output`.

Each agent keeps at most 16 ended background jobs. When a job ends past that number, Jig removes the oldest ended job whose result the agent read. If the agent read none, Jig removes the oldest ended job. A result counts as read when `job__output` or `jig.tools.job.wait` returned all of it, or when the `job_end` post held all of it. Running jobs are never removed.

### File safety

`write` and `edit` replace files atomically so a failed write leaves the original file intact. They preserve symlinks and permissions, and reject directories, non-regular files, read-only files, and files with more than one hard link.

The [changed-files example](../examples/hooks/changed-files.lua) adds a note for the model when a file that it read, edited, or wrote changes on disk.

## Call other tools

Trusted extensions can call any registered tool through `jig.tools`, even when the current agent cannot. The same applies to `ctx.tools` during tool execution. These calls run inline, skip tool hooks and produce no transcript entries. The calling agent’s sandbox applies. Model calls and scripts run by the `lua` tool still use the agent’s tool list and tool hooks.

Use `local result, err = jig.tools.work.search({ q = query })` in an agent-owned `ctx.async.start` task, an action handler, an attachment provider’s `complete` or `resolve` function, a tool hook or a tool’s `advance` function. Arguments and optional callbacks work as for `ctx.tools[name].execute`. A successful call returns the structured result or plain text and `nil`. A failed call returns `nil` and an error string. See the [MCP example](../examples/tools/watch_pipeline.lua).

In extensions, each registered tool is a **callable table**. Lua uses its `__call` metamethod when you call the table. You can inspect the tool and then call the same entry:

```lua
local search = jig.tools.work and jig.tools.work.search
if not search then return nil, "Search is unavailable" end
local label = search.description
local result, err = search({ q = "release" })
if err then return nil, err end
return label, result
```

In a model script, `jig.tools.work.search` is a function. Use `jig.catalog.describe` for metadata.

Initialization and synchronous formatting can read metadata. Look up MCP tools inside the callback because servers can connect later. A saved entry calls the implementation from the original lookup. If a refresh removes or replaces that MCP tool, the saved call returns an error.

`ctx.tools` maps tool names to `{ advance, execute, rendercall, renderresult, renderprogress }`.

- `ctx.tools[name].advance(args?, state?)` evaluates one stage and returns `result, err, next_state`. It never starts a job or saves a checkpoint, and does not accept a callback. Calling `advance` from a render function or after the tool call ends raises an error.
- `ctx.tools[name].execute(args?)` consumes every stage inline. If the enclosing stage repeats after restart, the entire nested call can repeat. It returns `result, err` without raising. `result` holds the fields listed in the table above, or the tool's text when it has none. Only the outer tool can save job state. The call's output is dropped. Wrap it in `assert(...)` if you want failures to raise. The call is hidden in the UI. Maximum nesting depth is 16. Calling `execute` from a render function or after the tool call ends raises an error.
- `ctx.tools[name].execute(args, callback)` calls the function `callback` for each value that the tool outputs while it runs, until the function returns a value other than `nil`. That value ends the call and becomes its result. Pass `ctx.output` to forward the nested call's output to the calling tool's output. For a tool that writes no output, the function receives the text made from its result. It does not receive `err`. A tool for [MCP events](configuration.md#events) passes each event. The function can wait and call other tools. An error in it ends the call and is raised.
- If a tool returns the unmodified result of its last `ctx.tools` call (such as `return ctx.tools.read.execute(args)`), any images from that result are forwarded.
- `ctx.tools[name].rendercall(args?)` and `ctx.tools[name].renderresult({ result = result, output = output })` return the tool's formatted call or result (a span list for `summary` and a MIME-bundled part list for `body` on built-in tools, or the underlying function's return values for Lua tools).

## Extend or replace a built-in tool

Set `extends = "<name>"` to extend an existing registered tool. Every omitted field inherits from that tool (`name`, `description`, `icon`, `prompt`, `parameters`, `result`, annotations, `visibility`, `background`, `advance`, `rendercall`, `renderresult`, and `renderprogress`). Leaving `name` out replaces the extended tool in place. Setting a different `name` registers a derived tool. Inside the extending tool, `ctx.tools[base_name]` calls the extended tool directly as part of the same call without running hooks again. Both write to the same output. Pass a function to the call to change the extended tool's output.

Registering a tool with an existing `name` and no `extends` replaces that tool from scratch without inheriting fields or renderers.

`jig.tools[name]` returns a fresh callable table with `{ name, description, icon, prompt, parameters, result, visibility, background, annotations }` for any registered tool (including `agent.spawn` and connected MCP tools), or `nil` if unregistered. `result` is the tool's result JSON Schema, or `nil` when the tool has none. `annotations` holds semantic hints when known (`title`, `readonly`, `destructive`, `idempotent`, `open_world`, from builtins, Lua tools or MCP servers). `jig.tools` is read-only and cannot be iterated with `pairs`.

```lua
local bash = jig.tools.bash
local parameters = bash.parameters
parameters.properties.reason = { type = "string", description = "Why the command runs." }
table.insert(bash.prompt, "Give each bash command a short `reason`.")

jig.tool {
  extends = "bash",
  prompt = bash.prompt,
  parameters = parameters,
  advance = function(ctx, args)
    args.reason = nil
    return ctx.tools.bash.execute(args)
  end,
  rendercall = function(ctx, args)
    local summary, body = ctx.tools.bash.rendercall(args)
    if type(summary) == "string" then summary = { summary } end
    if type(summary) == "table" and args.reason and args.reason ~= "" then
      table.insert(summary, { "  " .. args.reason, { role = "muted" } })
    end
    return summary, body
  end,
}
```

See `examples/tools/described_bash.lua` and `examples/tools/strict_bash.lua` for complete examples.

You can also extend an MCP tool to highlight a code argument when its server does not set `contentMediaType` in its input schema:

```lua
if jig.tools.sandbox.run then
  jig.tool {
    extends = "sandbox.run",
    rendercall = function(_, args)
      return args.description or "", { { bundle = { ["text/javascript"] = args.code or "" } } }
    end,
  }
end
```

## Hooks

Register hooks with `jig.on(event, fn)` during `init.lua`. Hooks for each event run in registration order.

Every hook is `function(ctx, event)`. `ctx` describes the execution context (see [Callback context](#callback-context)) and must not be modified. `event` holds the hook payload. Mutate `event` to change the outcome. Each hook receives the changes from earlier hooks. Only `tool_call` and `before_turn_end` use their return values.

| Event | `event` | To change the outcome |
| --- | --- | --- |
| `session_start` | `reason` | None. |
| `agent_spawn` | Empty | None. |
| `turn_start` | Empty | None. |
| `step_start` | `step`, `cost`, `prompt`, `tools`, `messages` | Change `prompt`, `tools`, or `messages`. |
| `tool_call` | `id`, `origin`, `name`, `args` | Return a reason or a dialog. |
| `tool_yield` | `call`, `result` | Edit content, details, or progress before delivery. |
| `tool_result` | `call`, `result` or `output` and `details`, `is_error` | Edit the final result or error status. |
| `step_end` | `usage` when available | None. |
| `before_turn_end` | Empty | Return a prompt to continue the turn. |
| `turn_end` | Empty | None. |
| `agent_quiescent` | `reason`, `limit` | None. |
| `ui_attach` | `name`, `accept`, `options` | Change `options`. |
| `change_directory` | `old`, `new` | None. |
| `surface_view` | `id`, `views` | None. |

Tool hooks run for calls from the model or a Lua script. Each call includes `origin` (`model` or `script`) and `id` when available. A background launch reports the job ID. It does not confirm completion.

### `step_start` and `step_end`

A step is one model request, its reply, and any tool calls in that reply. These hooks run for steps in every agent, including child agents. Compaction requests are not steps and do not run step hooks.

`step_start` runs before each step's model request. `event.prompt` maps section names to section values. Edits apply to that step only. `event.step` is the number of the current step. The first step after the agent was quiescent is 1. `event.cost` is the USD that the agent and the agents below it spent since then.

A section is a string or a table. In a table, array elements are the section lines and string keys are nested subsections. Top-level sections render as `<section name="...">` tags. Shared `jig` subsections render first in order from most static to most dynamic (`docs`, `sandbox`, `skills`, `context`, `tools`, `agents`), followed by custom `jig` subsections sorted by name, then other top-level sections sorted by name, and finally a trailing `jig` section with `jig`'s lines and `directory`. This places the shared prefix before per-agent instructions and directory so child agents reuse the prompt cache. Other nested subsections render as Markdown headings sorted by name, one heading level deeper per level. Empty sections are omitted.

```lua
jig.on("step_start", function(_, event)
  event.prompt.notes = { "Today is " .. os.date("%A") .. ".", rules = "- Keep it short." }
end)
```

Output:

```
<section name="notes">
Today is Monday.

# rules

- Keep it short.
</section>
```

`event.prompt.jig` contains Jig's built-in sections. Its array lines hold the base prompt. Its subsections are `agents` (omitted when the agent cannot use the `agent__spawn` tool), `context`, `directory`, `docs`, `sandbox`, and `skills` (omitted when empty or when the agent cannot use the `skill` tool). Jig re-checks context files and skills on every step. After `step_start` hooks finish, Jig adds `event.prompt.jig.tools` with the guidelines for the offered tools. `event.prompt` also includes sections from [`jig.prompt`](configuration.md#context-files-and-system-prompt).

`event.tools` maps each tool name in the step to a copy of the tool definition sent to the model: `{ description, parameters, prompt }`. The tools of a namespace are in a nested table, such as `event.tools.job.stop`. Set a tool or a namespace to `nil` to omit it and its guidelines from the step. Calls to an omitted tool are rejected. A hook can edit tool fields, but cannot add new tools. The tool still receives the model's raw arguments, so narrowing a schema is safe. Unknown parameters fail if the model uses them. Changing the tool list across steps invalidates the provider's prompt cache.

```lua
jig.on("step_start", function(_, event)
  if event.tools.edit and event.tools.write then
    event.prompt.notes = "Keep notes in NOTES.md."
  end
  event.tools.job.stop = nil
end)
```

`event.messages` is a list of messages appended at the tail of this step only. Each entry is a string or `{ name = "namespace.name", text = "..." }`, where `name` is optional and the `jig` namespace is reserved. The model receives each entry in `<message>` tags after the conversation messages. The tags carry the entry's `name` when it has one. These messages are not stored in the session journal, do not appear in `jig.history()`, and are not shown in UI transcripts.

```lua
jig.on("step_start", function(_, event)
  table.insert(event.messages, { name = "reminder.brief", text = "Keep your reply brief." })
end)
```

This hook shows the model how many steps it has left:

```lua
jig.on("step_start", function(ctx, event)
  local limit = ctx.agent.limits.steps
  if not limit then return end
  table.insert(event.messages, ("You have %d steps remaining after this one."):format(limit - event.step))
end)
```

`step_end` runs when a step ends, after the model's reply and its tool calls finish, or when the step fails or is interrupted. `event.usage` contains the final request's `input`, `output`, `cache_read` and `cache_write` counts if reported. Every `step_start` pairs with a `step_end` unless the process runs out of memory.

```lua
jig.on("step_end", function(ctx)
  local entries = jig.history({ agent = ctx.agent.id, from = -1 })
  if entries and entries[1] then jig.notify("step ended on " .. entries[1].kind) end
end)
```

### `tool_call`

In hooks, replace `jig.tools[event.name].annotations.read_only` with
`jig.tools[event.name].annotations.readonly`. A missing hint is `nil`.
Hints can be inaccurate. Never use them to grant permissions or relax sandbox rules.


Runs before a model or script call executes. `event` contains `origin`, optional `id`, `name` and `args` (check `type(event.args) == "table"` before indexing).

- Return a string to block the call and send that string to the model as a failed result.
- Return a dialog handle (from `jig.ui.dialog`) to pause the call until the user responds. The return value of the dialog's `execute` function becomes the hook's result. Without `execute`, any answer lets the call run. Cancelling the dialog blocks the call.
- Return `nil` to allow the call.

A reply can contain several calls. Their `tool_call` hooks run concurrently, and the hooks for a later call can run first. After all the hooks finish, the allowed calls run concurrently. To find the order of the calls in the reply, read `calls` in the last assistant entry of `jig.history`.

```lua
jig.on("tool_call", function(_, event)
  if event.name ~= "bash" or type(event.args) ~= "table" then return end
  if type(event.args.command) == "string" and event.args.command:find("git push", 1, true) then
    return "pushing is for the user"
  end
end)

jig.on("tool_call", function(_, event)
  if event.name ~= "write" or type(event.args) ~= "table" then return end
  if type(event.args.path) ~= "string" then return end
  local question = { text = "Write " .. event.args.path .. "?", options = { "Yes", "No" }, selected = 2 }
  return jig.ui.dialog {
    items = { question },
    activity = "Waiting for permission",
    execute = function(_, answer)
      if not answer or answer[1] ~= "Yes" then return "the user said no" end
    end,
  }
end)
```

### `tool_yield`

A tool can yield updates while it runs. Each update contains new content, details, or progress. This hook runs before each update reaches callbacks or the UI. Edit `event.result.content`, `details`, or `progress`. Set `progress` to `nil` to suppress the update to the progress line or `false` to clear the line.

### `tool_result`

Runs before a tool's final result reaches the model or a Lua script. The fields of `event` depend on the tool's result:

- If the tool returned a result table, `event.result` contains it. Edit its `content`, `details`, or `presentation`. Earlier updates do not change.
- Otherwise, `event.result` is `nil`. Edit `event.output` or `event.details`. Changing `output` alone resets details, summary, and images.

In both cases, you can change `event.is_error`.

```lua
jig.on("tool_result", function(_, event)
  local result = event.result
  if result == nil then
    event.output = event.output:gsub("sk%-%w+", "[key]")
  elseif type(result.content) == "string" then
    result.content = result.content:gsub("sk%-%w+", "[key]")
  end
end)
```

### `session_start`

Runs after Jig loads the configuration for a session. `event.reason` is one of:

- `"new"`: the session is new.
- `"resume"`: the session existed before. A restart of Jig is also a resume.
- `"reload"`: Jig reloaded the configuration in place.

The next turn waits until the hook ends. UIs can attach while it runs. `ctx.agent` is the root agent. The hook does not run when a command loads the configuration without a session.

Use this hook for work at startup that [waits](#waiting). A module cannot wait while `require` loads it.

```lua
jig.on("session_start", function()
  local result = jig.exec({ "git", "branch", "--show-current" })
  if result and result.ok then jig.prompt.branch = "Branch: " .. result.stdout end
end)
```

### `agent_spawn` and `agent_quiescent`

These hooks run for every agent, child agents too. `ctx.agent.parent` is `nil` for the root agent. `agent_spawn` receives an empty event.

- `agent_spawn` runs once for each new agent, when its first turn starts and before `turn_start`. It does not run when a session is resumed, unless the agent has no reply yet. If the hook starts another agent, check `ctx.agent.parent` so that the new agent does not start one too.
- `agent_quiescent` runs each time an agent becomes [quiescent](configuration.md#child-agents): its turn ended, its background jobs ended, and no input would start a turn. An agent that ends a turn while a job still runs is not quiescent, so only `turn_end` runs then. Agents below it can still run. `event.reason` and `event.limit` match `ctx.wait`'s result.

An agent does not wait for its `agent_quiescent` hooks. A new prompt can start a turn while they run. A hook that wakes the agent, for example with `ctx.post`, makes it become quiescent again later, so the hook runs again. Such a hook needs a stop condition.

```lua
jig.on("agent_quiescent", function(ctx)
  jig.notify("agent " .. ctx.agent.id .. " has no work left")
end)
```

To recognize an agent in these hooks, set `vars` when you spawn it:

```lua
jig.on("agent_quiescent", function(ctx)
  local event = jig.vars.get("triage.event", { agent = ctx.agent.id })
  if event then jig.notify("triage of event " .. event .. " ended") end
end)
```

### `turn_start`, `before_turn_end` and `turn_end`

These hooks run for the turns of every agent, child agents too. `ctx.agent` names the agent of the turn. A turn starts when Jig sends a prompt or a post to an idle agent's model, or when a manual compaction starts. It ends when the agent is idle again. A prompt or post that waits when the model replies continues the turn. `event` is empty.

- `turn_start` runs before the first request of a turn.
- `before_turn_end` runs when the model replies and nothing waits. A hook that returns a string continues the turn with that string as a new prompt. The prompt shows in the transcript like a prompt from the user. After an interrupt, `before_turn_end` does not run. After 8 continuations in a row, the turn ends with a notice. A prompt from the user or a new turn resets the count.
- `turn_end` runs when the turn ends.

```lua
jig.on("before_turn_end", function()
  if not tests_pass() then return "The tests fail. Fix them." end
end)

jig.on("turn_end", function(ctx)
  if not ctx.agent.parent then jig.notify("done") end
end)
```

### `ui_attach`

Runs when a UI attaches with options. `event.name` holds the UI's name. `event.accept` lists its accepted MIME types in order of preference. An entry can be a pattern such as `"image/*"`. Types that are listed exactly precede those that a pattern matches. Each entry of `jig.ui.list()` has the same `accept` field. Change `event.options` in place. See [UI options](ui.md#options).

### `change_directory`

Runs after an agent moves to another directory. The `cd` tool moves an agent. A UI can move an agent while nothing runs. `event.old` and `event.new` hold the absolute paths of the two directories. `ctx.agent` names the agent that moved. `ctx.cwd` already uses the new directory. The hook does not run when Jig starts, when a session resumes, or when a child agent starts in its parent's directory.

```lua
jig.on("change_directory", function(ctx, event)
  jig.notify(ctx.agent.id .. " works in " .. event.new)
end)
```

### `surface_view`

Runs after the active UI views of a live surface change (when a UI opens, resizes, or closes a pane displaying the surface, or disconnects). `event.id` holds the surface identifier. `event.views` is a list of `{ ui, cols?, rows?, width?, height? }` entries across attached UIs, or an empty list when no UI displays the surface.

```lua
jig.on("surface_view", function(_, event)
  if event.id ~= "nvim" then return end
  local first = event.views[1]
  if first and first.cols and first.rows then
    resize_nvim(first.cols, first.rows)
  end
end)
```

### Converters (`jig.converter`)

Register converters during `init.lua` with `jig.converter`. A converter accepts MIME types, languages of fenced code blocks, or both. Jig runs them with the options of a UI when that UI requests [deferred content](protocol.md#deferred-content), such as an item of the `display` tool or a part of a surface.

```lua
jig.converter {
  from = "image/svg+xml",
  to = "image/png",
  convert = function(_, input)
    local res = jig.exec({ "resvg", "--width", "1200", "-", "-c" }, { stdin = input.data, timeout = 8 })
    return res and res.ok and res.stdout or nil
  end,
}
```

Attached UIs request conversions of fenced code blocks when they show a block whose language has a converter. The TUI accepts `image/png` in terminals with Kitty graphics. The web UI accepts SVG, HTML, and images. Jig prefers a type that the UI lists exactly in `attach.accept` to one that only a wildcard such as `image/*` matches. A wildcard never matches `text/html`. For each preference, Jig runs a second converter on the output of the first when no single converter returns such a type. With this converter and the one above, `dot` blocks show as diagrams in both UIs:

```lua
jig.converter {
  from = { lang = { "dot", "graphviz" } },
  to = "image/svg+xml",
  convert = function(_, input)
    local options = input.options or {}
    local roles = options.roles or {}
    local text = roles.normal or (options.theme_mode == "dark" and "#dddddd" or "#333333")
    local line = roles.muted or text
    local res = jig.exec({
      "dot", "-Tsvg", "-Gbgcolor=transparent",
      "-Ncolor=" .. line, "-Nfontcolor=" .. text, "-Ecolor=" .. line, "-Efontcolor=" .. text,
    }, { stdin = input.data, timeout = 8 })
    return res and res.ok and res.stdout or nil
  end,
}
```

Converters run outside the sandbox on text that a model wrote. Some diagram tools read files or fetch URLs that the text names. Disable that in the command that the converter runs.

- `from`: one of these forms:
  - A source MIME type or pattern, such as `"text/html"` or `"image/*"`.
  - A list of MIME types or patterns.
  - A table with `mime`, `lang`, or both, such as `{ lang = { "dot", "graphviz" }, mime = "text/vnd.graphviz" }`. Each field is a string or a list. With both, either one can match. `lang` matches the language of a fenced code block without regard to case. It cannot contain `/` or whitespace.
- `to`: concrete output MIME type (such as `"image/png"` or `"text/markdown"`).
- `convert(ctx, input)`: receives `{ mime?, lang?, data, path?, to, options?, ui? }`. `mime` is set for a MIME source and `lang` for a fenced code block. When a UI requests the conversion, `ui` is its name and `options` holds its options, decoded from JSON. The bundled UIs send the [colors of their theme](#converter-colors). Return raw bytes, `{ data = bytes }`, `{ path = out_path }` (up to 5 MiB; relative paths resolve against the calling agent's working directory), or `nil` to pass to the next matching converter.

Jig keeps recent conversions in memory until the configuration is reloaded. The journal records each `display` item and persisted surface. `<session id>/artifacts/` holds their sources.

#### Converter colors

`input.options` holds the requesting UI's theme colors:

```lua
{
  theme_mode = "dark",
  roles = { normal = "#ececec", muted = "#9a9a9a", accent = "#6ea0ff" },
}
```

- `theme_mode`: `"dark"` or `"light"`, from the background color.
- `roles`: the text color of each [role](ui.md#styled-text), as `#rrggbb`. A UI leaves out a role when its color is unknown, so use a default color for each role that the converter reads.

When these colors change, the UI requests the conversion again.

### Attachment providers (`jig.attachment`)

Register a provider in `init.lua` with `jig.attachment`. The UI uses the longest matching prefix. Use `complete` to suggest values and `resolve` to attach content. A provider with only `complete` inserts plain text.

The built-in `file` provider (`@`) lists one directory at a time. It uses the agent's working directory and read permissions. It includes ignored files and sorts hidden entries last. Text files larger than the default `read` limits contribute only their path and metadata.

```lua
jig.attachment {
  name = "task",
  prefix = "#",
  description = "Tasks",
  icon = "file",
  complete = function(ctx, query)
    if query:match("^jig%-ui/") then
      return {
        items = {
          { value = "jig-ui/T-210", label = "T-210", description = "Spec", icon = "file" },
        },
        separators = { "/" },
      }
    end
    return {
      items = { "jig-ui/" },
      separators = { "/" },
    }
  end,
  resolve = function(ctx, value)
    return { content = "Task " .. value, mime = "text/markdown" }
  end,
}
```

Fields for `jig.attachment`:

- `extends`: optional name of an existing registered provider. Omitted fields inherit from that provider.
- `name`: lowercase letters, digits, and underscores. Defaults to `extends` when omitted. Using the same name as `extends` replaces that provider in place.
- `prefix`: non-empty trigger prefix without whitespace or control characters. Defaults to `extends` when omitted. Collisions with other providers are rejected.
- `description`: optional description shown in completion menus.
- `icon`: optional opaque UI icon name or raw SVG string, or `false` to clear an inherited icon.
- `complete(ctx, query)`: optional completion callback, or `false` to clear an inherited callback. Receives the extension `ctx` and the active query text excluding the trigger prefix.
- `resolve(ctx, value)`: optional resolution callback, or `false` to clear an inherited callback. Never invoked by `complete`.

At least one of `complete` or `resolve` must be present after inheritance. Registration outside `init.lua`, duplicate names (without same-name `extends`), and colliding prefixes fail immediately.

Replace the `get(name)` method on `jig.attachment` with `jig.attachments[name]`. Unknown names return `nil`.
Capture the provider before extending it. Later lookups return the replacement.
Lua callbacks can wait for `ctx.async` tasks and MCP tools when called from actions or other providers.
Call builtin callbacks from attachment callbacks so they use the agent’s directory and sandbox.

```lua
local orig = assert(jig.attachments["task"])
jig.attachment {
  extends = "task",
  complete = function(ctx, query)
    return orig.complete(ctx, query)
  end,
  resolve = function(ctx, value)
    return orig.resolve(ctx, value)
  end,
}
```

`complete(ctx, query)` returns either:

- A flat list of candidates (`string` or `{ value, label?, description?, icon? }`).
- A table `{ items?, separators?, incomplete? }`, where `separators` is a list of non-empty literal strings that trigger follow-up completion and `incomplete` marks truncated results.

For example, typing `#jig` sends `"jig"` to `complete`. Selecting `jig-ui/` triggers a second request with `"jig-ui/"` because `/` is in `separators`. The menu shows `label` ("T-210") and `description` ("Spec"). Selecting the item inserts `#jig-ui/T-210`. On submission, `resolve` receives `"jig-ui/T-210"`.

Return the full value without the trigger prefix. For `#jig-ui/T`, return `jig-ui/T-210`. The UI filters the last component locally. It requests a new list when the part through the last separator changes. Set `incomplete = true` to request another search after typing pauses.

Each result can contain up to 1,000 candidates and 32 separators. The JSON limit is 1 MiB.

On submission, Jig calls `resolve(ctx, value)` once per distinct provider and value, in prompt order.

`resolve(ctx, value)` returns one of:

- A UTF-8 string (up to 256 KiB) used as the captured text content.
- A table `{ content, mime?, icon?, summary?, body? }`:
  - `content`: required raw UTF-8 text (up to 256 KiB) or image bytes (up to 5 MiB when `mime` is a supported image type).
  - `mime`: optional concrete MIME type.
  - `icon`: optional UI icon name or raw SVG string.
  - `summary`: optional UI summary block shown next to the reference identifier.
  - `body`: optional UI MIME-bundle parts shown when expanded.
- `nil` or `nil, error_message` to reject the entire prompt send and preserve the draft.

Jig wraps each resolved reference in `<attachment type="…" ref="…">` tags. For images, Jig sends a native image block between the tags. Text-only models receive an omission notice in its place.

Limits for reference resolution on one prompt:

- At most 64 attachment occurrences.
- At most 256 KiB per extension text attachment.
- At most 1 MiB aggregate resolved reference text per prompt.
- At most 256 KiB serialized JSON for UI `summary` and `body` per reference.
- At most 8 images total (direct images and image-valued references combined), 5 MiB per image.


### Extension events

Extensions can register and emit their own namespaced events with `jig.on`, `jig.emit`, and `ctx.emit`. No separate declaration step is needed.

- Subscribe during `init.lua` with `jig.on("namespace.name", fn)`. Bare names without a dot stay reserved for built-in events.
- Emit with `jig.emit(namespace, name, event?)` (uses a host context) or `ctx.emit(namespace, name, event?)` (forwards the caller's `ctx`). Requiring separate `namespace` and `name` arguments prevents extensions from emitting built-in events.
- Both `namespace` and `name` must start with a lowercase ASCII letter and contain only lowercase ASCII letters, digits, and underscores. The `jig` namespace is reserved.
- Every extension event follows one pattern: handlers run in registration order with `(ctx, event)`, mutate `event` in place, and have their return values ignored. `emit` defaults `event` to `{}` when omitted and returns `event`.
- Handlers may yield (for example by calling `jig.exec`). A handler that raises an error emits an error notice and later handlers continue. Interrupts and hook timeouts stop dispatch immediately.

```lua
jig.on("project.resolve", function(_, event)
  if event.root then return end
  if jig.fs.stat(jig.fs.path.join(event.dir, ".jj")) then
    event.root = event.dir
  end
end)

local resolved = jig.emit("project", "resolve", { dir = jig.fs.path.resolve(".") })
local root = resolved.root or resolved.dir
```

[examples/hooks/project.lua](../examples/hooks/project.lua) implements jj and git project-root resolution as a Lua extension on `project.resolve`.

### Hook errors and interrupts

A hook has 10 seconds of Lua execution time. Time spent waiting on yielding calls such as `jig.exec`, `jig.models.text`, `jig.models.classify`, `jig.models.transcribe`, `ctx.wait`, `jig.time.sleep`, or `jig.ui.dialog` does not count. A hook that runs longer stops with the error "timed out". A hook that raises an error emits a notice:

- A failing `tool_call` hook blocks the call.
- A failing `tool_yield` hook withholds the update and stops the tool.
- A failing `tool_result` hook withholds the result.
- Notices for all three tool hooks omit the Lua error message.
- If the user interrupts a turn while `tool_result` hooks run, short hooks finish. Long hooks stop and withhold the result.
- An interrupt stops only the hooks about that agent's calls and runs. An interrupt of the root does not stop a child agent's hooks.
- `step_end`, `turn_end`, and `agent_quiescent` still run to completion within the hook time limit after an agent interrupt. Core shutdown does not start new `agent_quiescent` hooks and waits up to 2 seconds for running ones before aborting them.
- `pcall`, `xpcall` and `coroutine.resume` do not catch an interrupt.
- Errors in `session_start`, `agent_spawn`, `agent_quiescent`, `step_start`, `step_end`, `turn_start`, `before_turn_end`, `turn_end`, `ui_attach`, `change_directory`, `surface_view`, converters, and extension events make no change.

## Notices

```lua
jig.notify("tests passed")
jig.notify("retrying request", "warning")
jig.notify("tests failed", "error")
jig.notify({
  ["text/markdown"] = "Login required: [Sign in](https://example.com/auth)",
  ["text/plain"] = "Login required: https://example.com/auth",
})
```

`jig.notify(content, level?)` shows a notice to the user. `content` can be a string, a styled segment, or a MIME bundle table keyed by MIME type. The core negotiates a MIME bundle against each client's accepted MIME types. `level` is `"info"` (default), `"warning"`, or `"error"`. Any other value raises an error. An `"info"` notice emitted during `init.lua` reaches the first UI that attaches. A `"warning"` or `"error"` notice emitted then reaches each UI that attaches.

To send a terminal or push notification too, pass a table with `alert` instead of `level`. Set `alert` to `true` to send the plain text of `content`, or to `{ title?, body }` to send other text. The table can also set `level`.

```lua
jig.notify("Build failed", { level = "error", alert = true })
```

## Session usage and jobs

`jig.usage(options?)` returns token and cost totals for `options.agent` (defaulting to the root agent in extensions, or the calling agent in `lua` tool scripts; `/0` and `/N` shorthand are accepted). Optional `options.include_children` defaults to `true`. Returns `nil` and an error string for an unknown agent or when no session is active:

- `input`, `output`, `cache_read`, `cache_write`: integer token counts.
- `cost`: total cost in USD for models with configured prices.
- `unpriced`: count of used models without configured prices.
- `models`: table keyed by `provider/name`, each with `input`, `output`, `cache_read`, `cache_write`, and optional `cost`.
- `cache_hit`: fraction of prompt tokens served from cache (`0` to `1`), or `nil` if no prompt tokens have been sent.
- `context`: `{ tokens, window }` for the target agent itself, or `nil` if unknown.

`jig.jobs.list(options?)` returns a list of `{ id, agent, tool, label, progress, status, elapsed, active_ago }` tables in creation order (`status` is `"running"`, `"completed"`, `"failed"`, or `"stopped"`). `active_ago` is the seconds since the last output or progress update while running, or `nil` before any activity and once ended. `options.agent` follows the same default as `jig.usage`, and `options.include_children` defaults to `false`. `jig.jobs.get(id)` returns one job table by its core-wide unique ID, including its buffered `output`, or `nil` if unknown. Both return `nil` and an error string when no session is active (`list` also does so for an unknown agent).

`jig.vars.get(name, options?)`, `jig.vars.set(name, value, options?)`, and `jig.vars.list(options?)` read and write session variables (or agent variables when `options.agent` is set; agent reads do not fall back to session variables). `options.agent` accepts canonical IDs and `/0` or `/N` shorthand, and `options.persist = true` writes the change to the journal. `jig.vars.set` returns `true` on success, or `nil` and an error string for an unknown agent or when an agent-scoped write runs before a session is active. Session variables work in `init.lua` before a core starts.

## JSON

```lua
local text = jig.json.encode({ a = 1 })
local value = jig.json.decode('{"a":1}')
local empty = jig.json.encode(jig.json.array())   -- []
```

- `jig.json.encode(value)` encodes Lua values to JSON. Empty tables encode as `{}` unless marked with `jig.json.array(table?)`. Raises an error on non-UTF-8 strings, non-finite numbers, non-string object keys, unsupported types, or nesting deeper than 64.
- `jig.json.decode(text)` parses JSON. See [Null values](#null-values). Raises an error on invalid JSON or nesting deeper than 64.
- `jig.json.array(table?)` marks a table as a JSON array (or creates an empty one).
- `jig.json.isnull(table, key)` returns whether the value at `key` is a JSON `null`. It returns `false` for a missing key.

### Null values

These rules apply to every JSON value that Lua code receives, such as tool arguments and results, hook events, `jig.store` values, and the result of `jig.json.decode`:

- A `null` field of an object reads as `nil`. Encoding the table writes the `null` back, unless you assign the field first.
- A `null` in an array or at the top level is `jig.json.null`. This value is truthy.

```lua
local issue = jig.json.decode('{"id":1,"assignee":null}')
local name = issue.assignee or "nobody"      -- "nobody"
jig.json.isnull(issue, "assignee")           -- true
issue.assignee = nil
jig.json.encode(issue)                       -- {"id":1}
```

`pairs` and `next` skip `null` fields, so a table copied with them loses these fields. Replacing the metatable of a decoded table also removes them.

To write a `null` field, assign `jig.json.null`:

```lua
jig.json.encode({ assignee = jig.json.null })   -- {"assignee":null}
```

## Content

### Images

`jig.content.image(bytes)` creates an immutable `jig.Media` from the bytes of a PNG, JPEG, GIF, or WebP file. It determines the type from the bytes and raises an error for any other format.

```lua
local image = jig.content.image(assert(jig.fs.read("chart.png")))
local body = { { title = "Chart", bundle = { [image.mime] = image } } }
```

- `image.kind` is `"image"`, `image.mime` is the MIME type, and `image.size` is the size in bytes.
- `image:bytes()` returns the bytes. Each call returns the same string without copying it.
- A part's `bundle` accepts an image under the image's own MIME type.
- An image has no JSON form. `jig.json.encode` raises an error for a value that contains one.
- The images that one value refers to can hold as many bytes in total as the VM's memory limit. An image counts each time it appears.
- In a `lua` script, print or return an image to send it to the model.

### Sequences

Use `..` to join images with strings, other images, and sequences. The result is an immutable `jig.ContentSequence`:

```lua
local content = "Before: " .. before .. "\nAfter: " .. after
```

A sequence is flat, and adjacent strings become one text item. Convert numbers and tables to strings before you join them. Like an image, a sequence has no JSON form, and a `lua` script can print or return one.

`jig.content.items(content)` iterates over any content:

```lua
for kind, value in jig.content.items(content) do
  if kind == "text" then print(value)
  elseif kind == "image" then print(value.mime, value.size)
  else print(jig.json.encode(value)) end
end
```

| Content | Items |
| --- | --- |
| `nil` | None |
| String | One `"text"` item |
| `jig.Media` | One `"image"` item |
| `jig.ContentSequence` | A `"text"` or `"image"` item for each entry, in order |
| Any other JSON value, including `false`, `jig.json.null`, and an array | One `"json"` item |

For files, paths, commands and hashes, see [Library](library.md).

See `examples/tools/` and `examples/hooks/` for complete modules.
