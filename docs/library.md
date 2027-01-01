# Library

Extensions access files, paths, commands, hashes, and random values through tables under `jig`. Each function behaves consistently across platforms.

## Paths and errors

- A relative path starts at the directory where Jig started. This directory does not change while Jig runs. To target an agent's working directory, pass `jig.fs.path.resolve(ctx.cwd, path)` or `{ cwd = ctx.cwd }` to `jig.exec`.
- I/O and command failures return `nil` and an error such as `"notes.txt: file not found"` instead of raising. Invalid argument types or values raise. `jig.fs.lines` also raises during iteration if a line exceeds 64 MiB or reading fails. `jig.crypto.randomuuid` and `jig.crypto.randombytes` raise if the system random source fails.
- The library runs outside the sandbox. The sandbox limits the agent, not user extensions.
- `loadfile` and `dofile` resolve relative paths against the same directory, enforce the 64 MiB read limit, require a non-empty path (never reading standard input), and accept text chunks only (mode `"t"`).

## Files

```lua
local fs = jig.fs
local text, err = fs.read("notes.txt")       -- at most 64 MiB
for line in fs.lines("notes.txt") do print(line) end
fs.write("notes.txt", "one\n")
fs.write("notes.txt", "two\n", { append = true })
fs.write("new.txt", "", { exclusive = true, mode = tonumber("600", 8) })
fs.stat("notes.txt")      -- { type = "file", size = 8, mtime = 1767225600.5 }
fs.lstat("link")          -- { type = "symlink", ... }
fs.list("src")            -- { { name = "main.zig", type = "file" }, ... }
fs.realpath("link")       -- the absolute path with no links
fs.mkdir("a/b", { parents = true })
fs.remove("a", { recursive = true })
fs.rename("old.txt", "new.txt")
local dir = fs.tempdir("my-")  -- such as "/tmp/my-3f2a9c0d1e4b5a6f"
```

- `lines` yields each line without its trailing `\n`. The file closes when the loop finishes or exits via `break`. If opening the file fails, `lines` returns `nil, err`. Check the return value before iterating if the file may be missing.
- `stat` and `lstat` return `nil` with no error when the path does not exist. `type` is `"file"`, `"directory"`, `"symlink"`, or `"other"`.
- `list` sorts entries by name.
- `write` creates the file if it does not exist. `mode` applies only to new files.
- `mkdir` creates a directory. With `parents`, it creates missing parent directories and succeeds if the directory already exists.
- `remove` deletes a file or an empty directory. With `recursive`, it deletes a directory and its contents.
- `tempdir(prefix?)` creates a directory accessible only to the current user (default prefix `"jig-"`). Remove it when done.

## Paths

`jig.fs.path` works on paths as text. Its functions do not touch the file system and do not fail.

```lua
local path = jig.fs.path
path.join("src", "main.zig")          -- "src/main.zig"
path.resolve("src", "../docs")        -- "/work/docs" in /work
path.relative("/a/b", "/a/c")         -- "../c"
path.dirname("/a/b.txt")              -- "/a", or nil for "/" or a single-component path
path.basename("/a/b.txt")             -- "b.txt"
path.extname("b.tar.gz")              -- ".gz"
path.isabsolute("/a")                 -- true
path.expand("~/notes")                -- "/Users/me/notes" (expands "~" or leading "~/")
path.match("src/**.zig", "src/a/b.zig") -- true
path.home()                           -- "/Users/me", or nil
path.temp()                           -- TMPDIR or "/tmp"
```

- `resolve` removes `.` and `..` and does not follow links.
- `match` uses sandbox glob syntax: `*` and `?` match within one path segment; `**` matches across segments.

## Commands

```lua
local result, err = jig.exec({ "git", "rev-parse", "HEAD" })
if result and result.ok then print(result.stdout) end
jig.exec({ "git", "status", "--short" }, { cwd = "sub" })
jig.exec({ "wc", "-l" }, { stdin = "a\nb\n" })
jig.exec({ "make" }, { env = { CC = "clang", CFLAGS = false }, timeout = 120, stdout = false })
jig.exec({ "/bin/sh", "-c", "ls | wc -l" })
jig.exec({ "make" }, { stdout = function(text) size = size + #text end })
```

- `argv` is the program and its arguments. Jig does not use a shell. To run a shell command, run the shell.
- The result is `{ ok, code, signal, timed_out, stdout, stderr }`. `ok` is true when the command exits with code 0 and does not time out.
- A command ended by a signal sets `signal` to the signal's name, such as `"SIGKILL"`, and sets `code` to -1.
- A relative `cwd` starts at the directory where Jig started. The command runs there when `cwd` is omitted.
- `env` changes Jig's environment for the command. Set a key to `false` to unset it. `clear_env = true` starts from an empty environment.
- `stdin` is written to standard input. Standard input is empty when omitted.
- `stdout = false` or `stderr = false` discards that output.
- `stdout` or `stderr` can be a function. It receives each chunk of output as a string while the command runs. A chunk can end in the middle of a line. That field of the result is an empty string. The 64 MiB limit does not apply to that stream. The command waits when the function is slow. An error in the function ends the command and is raised.
- An unknown option is an error.
- The command runs in its own process group. On timeout (default 30 seconds), Jig sends SIGTERM to the process group, then SIGKILL 2 seconds later. The result has `timed_out = true` and the output read so far.
- `exec` returns `nil, err` if the command cannot start, is interrupted, or writes more than 64 MiB to a stream that no function receives.
- In extensions, `exec` yields so that other Lua code keeps running. See [Waiting](tools-and-hooks.md#waiting).

## Time

`jig.time` provides wall-clock time, a monotonic clock, calendar formatting, and interruptible sleep. It is also available inside the `lua` tool.

```lua
local start = jig.time.monotonic()
local wall = jig.time.now()                    -- fractional Unix seconds
local iso = jig.time.date()                    -- default: "!%Y-%m-%dT%H:%M:%SZ"
local parts = jig.time.date("!*t", wall)       -- { year, month, day, hour, min, sec, wday, yday, isdst }
local ok = jig.time.sleep(0.5)                 -- true if elapsed, false if interrupted
local elapsed = jig.time.monotonic() - start
```

- `jig.time.sleep(seconds)` yields so that other Lua code keeps running. It wakes immediately on interrupt or timeout.
- `jig.time.date(format, timestamp)` prefixes `format` with `"!"` for UTC, or uses local time without `"!"`. Unknown format specifiers raise.

## Session store

`jig.store` is a session-scoped key-value store of JSON values shared across extensions, the root agent, child agents, and repeated `lua` tool calls. Recorded sessions persist it atomically to `<session_dir>/<id>/store.json`.

```lua
jig.store.set("run/step", { index = 1, done = false })
local state = jig.store.get("run/step")
local keys = jig.store.keys("run/")   -- sorted list of matching keys
jig.store.delete("run/step")          -- true if removed
jig.store.clear()
```

- Keys must be non-empty strings of at most 256 bytes.
- Values must be JSON-serializable (`string`, `number`, `boolean`, tables, or `jig.json.null`). Passing `nil` to `jig.store.set` deletes the key. A stored `null` follows the rules in [Null values](tools-and-hooks.md#null-values).
- `jig.lua.store_bytes` limits the total bytes of the stored keys and JSON (default 8 MiB). A store that is already above a lowered limit keeps its values.
- When jig cannot read `store.json`, it keeps the file. `jig.store.set` and `jig.store.delete` then raise an error. `jig.store.clear()` deletes the file.
- To reuse Lua helpers across `lua` tool calls, store the Lua source string under a key and run `assert(load(jig.store.get(key), "=" .. key, "t"))()`.

## Hashes and random values

`jig.crypto` is available in both extensions and the `lua` tool.

```lua
jig.crypto.sha256("abc")     -- "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
jig.crypto.randomuuid()      -- such as "3b241101-e2bb-4255-8caf-4136c566a962"
jig.crypto.randombytes(16)   -- 16 random bytes, at most 1 MiB
```

## Platform

`jig.platform` holds the host operating system and CPU architecture as read-only strings. It is available in both extensions and the `lua` tool.

```lua
jig.platform.os    -- "macos", "linux", ...
jig.platform.arch  -- "aarch64", "x86_64", ...
```

## Model calls

`jig.models` is available in both extensions and the `lua` tool.

```lua
local catalog = jig.models.list()
local reply, err = jig.models.text({
  model = "anthropic/claude-haiku-4-5", -- required; pass ctx.agent.model to use the calling agent's model
  system = "Write a concise title of at most 6 words.",
  prompt = "Fix session title persistence",
  thinking = "off",
  max_output = 32,
  timeout = 30,
})
if reply then print(reply.text) end
```

- `jig.models.text(req)` sends one stateless text completion through Jig's configured providers and credentials, without tools, agent history, or hooks.
- Pass either `prompt` (a single user message) or `messages` (a non-empty list of `{ role = "user"|"assistant", text = "..." }`), not both.
- `thinking` defaults to `"off"` and clamps to the nearest level the model supports.
- `max_output` overrides the model's output token limit for this request. `timeout` defaults to 60 seconds.
- `schema` is a JSON Schema for the reply. See [Structured replies](#structured-replies).
- On success, returns `{ text, thinking, finish, model, usage = { input, output, cache_read, cache_write } }`. With a `schema`, the reply also has `data`.
- `model` is required (`"provider/name"` or a unique model name). Pass `ctx.agent.model` in extensions, or the current agent's `model` field in the `lua` tool, to use the calling agent's model.
- When called from an agent context, the reply's usage counts toward the calling agent without changing its context window. Outside an agent, such as a `ui_attach` hook, usage is not counted toward any agent.
- Invalid argument types or values raise. Runtime and provider failures (such as no model, unknown or unavailable model, HTTP error, timeout, or abort) return `nil, err`.
- In extensions, `jig.models.text`, `jig.models.classify`, and `jig.models.transcribe` yield while waiting so other Lua hooks and tasks keep running. In the `lua` tool, calls run concurrently inside `jig.async` tasks and are capped by `jig.lua.model_calls` (default 50).
- `jig.models.transcribe(req)` transcribes raw audio bytes (`model`, `data`, `media_type`, optional `language`, `terms`, `prompt`, `timeout`) with a configured transcription model and returns `{ text, model }` or `nil, err`. `model` is required. `terms` is a list of vocabulary strings translated per provider shape (`keyterm` query parameters for `deepgram_listen`, comma-joined `prompt` for `openai_transcriptions`). `jig.models.transcribe` does not inherit `jig.transcription` settings implicitly.
- `jig.models.list()` returns read-only metadata for all available models (`name`, `provider`, `full_name`, `kind`, `context_window`, `max_output`, `images`, `default`, `thinking`, and optional `cost`). `default` is `true` for the active voice-prompt transcription model.

#### Structured replies

Pass a JSON Schema in `schema` to receive a decoded table in `reply.data`:

```lua
local reply, err = jig.models.text({
  model = "anthropic/claude-haiku-4-5",
  prompt = "Triage this alert: " .. alert,
  schema = {
    type = "object",
    properties = {
      route = { type = "string", enum = { "wake", "digest", "drop" } },
      reason = { type = "string" },
    },
    required = { "route" },
  },
})
if reply and reply.data.route == "wake" then wake(reply.data.reason) end
```

- The schema's root must have `type = "object"`. Any other root raises.
- `reply.text` holds the JSON encoding of `reply.data`.
- The call returns `nil, err` when the provider cannot enforce the schema. Every provider except `gemini` rejects keywords such as `oneOf` and `$ref`, objects without `properties` or allowing additional properties, arrays without `items`, and root `anyOf`. Anthropic also caps optional properties at 24.
- The call returns `nil, err` when the reply reached the output limit, was refused, or is not a JSON object. A model that reasons counts its reasoning toward `max_output`.
- Jig does not check the reply against the schema. Check a field before you use it if the model's provider might ignore `schema`.

#### Classification

`jig.models.classify` asks a classifier model questions about an input. The model returns probabilities instead of text, which is faster and cheaper than a chat model:

```lua
local reply, err = jig.models.classify({
  model = "workers-ai/clef-2",
  input = event, -- a string or a table
  questions = {
    urgent = { prompt = "Is this urgent?" },
    route = {
      prompt = "What should happen?",
      options = { wake = "Needs action now", digest = "Can wait", drop = "Noise" },
    },
    impact = { prompt = "How severe is it?", levels = { "None", "Minor", "Major" } },
  },
})
if reply and reply.answers.urgent.probability > 0.8 then wake(event) end
```

A question's fields determine its type:

| Type | Question | Answer |
| --- | --- | --- |
| Yes/no | Optional `yes` and `no` answer descriptions | `{ probability }`, the probability of yes |
| Choice | `options`: descriptions by name, or a list of names | `{ choice, probabilities, confidence }`, with `probabilities` by name |
| Rating | `levels`: descriptions from the lowest to the highest | `{ score, probabilities, confidence }`, with `probabilities` in `levels` order |

- A score is the average level, weighted by probability. The lowest level is 1.
- On success, returns `{ answers, model, usage }`, with `answers` by question name. Runtime and provider failures return `nil, err`. Invalid arguments raise.
- `model` is required (`"provider/name"` or a unique classifier model name). Chat models cannot classify. The built-in classifier models are `clef-2`, `clef`, and `clef-flash` under `workers-ai` and `cloudflare-ai-gateway`, and `gemini-decision-2` and `gemini-decision-1` under `google`.
- Usage counts toward the calling agent, as for `jig.models.text`.
- Test a cutoff on your own data before you depend on it.

## Timers

```lua
local once = jig.after(5, function(ctx)
  jig.notify("five seconds passed at " .. tostring(ctx.now))
end)

local tick = jig.every(1.5, function(ctx)
  jig.notify("tick")
end)

once:cancel()
tick:cancel()
```

- `jig.after(seconds, fn)` runs `fn(ctx)` once after `seconds` (a finite number from 0 to 1e9).
- `jig.every(seconds, fn)` runs `fn(ctx)` repeatedly every `seconds` (a finite number greater than 0 and at most 1e9). The next tick starts `seconds` after the previous tick ends, so missed ticks run once.
- Both return a handle with `timer:cancel()`. Calling `cancel()` on an ended or canceled timer does nothing.
- Callbacks receive a base context without `ctx.agent` and run under the 10-second hook CPU budget. To schedule a one-shot timer bound to an agent's context, use `ctx.after(seconds, fn)` (see [Callback context](tools-and-hooks.md#callback-context)).
- Errors in a callback report a notice. Repeating timers keep ticking after an error.
- At most 256 timers can be active at once. Reloading configuration stops all timers.

## Structured concurrency

Extensions use `ctx.async`, which every callback context has. Scripts of the `lua` tool use `jig.async`. Both have the functions `start`, `waitany`, `all`, `race`, and `timeout`.

```lua
jig.on("turn_start", function(ctx)
  local results, errors = ctx.async.all(
    function() return jig.time.sleep(0.1) end,
    function() return jig.models.text({ model = ctx.agent.model, prompt = "summarize" }) end
  )

  local winner, ok, val = ctx.async.race(
    function() return "fast" end,
    function() jig.time.sleep(5); return "slow" end
  )

  local ok2, val2 = ctx.async.timeout(1, function()
    return jig.time.sleep(10)
  end)

  ctx.async.start(function(ctx)
    local reply = jig.models.text({ model = ctx.agent.model, prompt = "Write a title" })
    if reply then ctx.set("title", reply.text) end
  end)
end)
```

- `all(...)` runs functions concurrently and returns `results, errors` tables indexed by position.
- `race(...)` runs functions concurrently, cancels and joins all losers once the first finishes, and returns `winner_index, ok, ...`.
- `timeout(seconds, fn)` races `fn` against `jig.time.sleep(seconds)`, cancels and joins the loser, and returns `ok, ...` or `false, "timeout"`.
- Interrupting the callback or script cancels its `all`, `race`, and `timeout` functions.
- `start(fn)` returns a task that runs `fn`.
- `waitany(...)` yields until any of the given tasks finishes and returns that task.
- `task:wait()` yields until the task completes and returns `true, ...` (preserving multiple return values and `nil` holes) or `false, err` (`false, "canceled"` if canceled before completion). Subsequent calls return the cached outcome.
- `task:cancel()` cancels the task without yielding. Calling it on a finished task is a no-op.
- `task:done()` returns whether the task has reached its terminal state.
- `task` implements `__close`, so `local t <close> = ctx.async.start(fn)` cancels the task on scope exit and joins it when yieldable.
- A callback, task, or script has at most 16 concurrent background waits. Excess waits run in FIFO order.

### Tasks in extensions

A task from `ctx.async.start(fn)` continues after the callback returns. Use it for work that must not delay the callback, such as a model request in a `turn_start` hook.

- `fn(ctx)` runs once the callback yields or returns. It receives a new context for the same agent.
- The task belongs to `ctx`'s agent, or to the loaded configuration when `ctx` has no agent. A task that another task starts has the same owner and continues when the other task is canceled.
- The task continues when the agent is interrupted or its turn ends. Stopping the agent, reloading the configuration, and stopping the core cancel it.
- The task does not delay requests or keep the agent busy.
- An error in the task shows a notice, unless a callback is waiting for the task.
- Any callback can wait for the task. Interrupting that callback ends the wait but not the task.
- In an agent-owned task, use `jig.tools` to call a tool. The task has its own context.
- A task can use 10 seconds of Lua execution time between two waits. At most 256 tasks can run at once.

### Tasks in scripts

A task from `jig.async.start(fn)` belongs to the script. When the script exits (normally, on error, or on abort), all unfinished tasks are canceled and joined before the exit completes. A script can have at most 256 live tasks.
