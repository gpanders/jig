# Examples

Small Lua modules demonstrating the `jig` API.

Copy any module to the configuration directory (`$XDG_CONFIG_HOME/jig`, default `~/.config/jig`). Load it with `require` from `init.lua`, as shown in [init.lua](init.lua). For editor completion and type checking, see [Paths and editor support](../docs/configuration.md#paths-and-editor-support).

| File | Demonstrates |
| --- | --- |
| [sandbox.lua](sandbox.lua) | Enabling the sandbox with a starter policy. |
| [tui/footer.lua](tui/footer.lua) | Setting a TUI footer with directory, usage, cache hit rate, and model. |
| [tui/editor.lua](tui/editor.lua) | Adding the run time to the TUI's default editor borders with `${run.started\|elapsed}`. |
| [providers.lua](providers.lua) | Adding a custom provider and a credential command. |
| [tools/now.lua](tools/now.lua) | A minimal tool with no arguments. |
| [tools/build.lua](tools/build.lua) | A tool whose `background` parameter defaults to true, so a call returns a job number at once. |
| [tools/watch_pipeline.lua](tools/watch_pipeline.lua) | Following the events of an MCP server with a callback until a pipeline finishes. |
| [tools/todo.lua](tools/todo.lua) | Tool arguments, module state, soft failures, results, `rendercall`, and `renderresult`. |
| [tools/question.lua](tools/question.lua) | A tool that asks the user questions with `jig.ui.dialog` and waits for the answers with `handle:wait()`. |
| [tools/strict_bash.lua](tools/strict_bash.lua) | Replacing a built-in tool and delegating through `ctx.tools`. |
| [tools/described_bash.lua](tools/described_bash.lua) | Extending a built-in tool's schema, prompt, and `rendercall`. |
| [hooks/guard.lua](hooks/guard.lua) | Blocking commands in a `tool_call` hook. |
| [hooks/redact.lua](hooks/redact.lua) | Redacting secrets in a `tool_result` hook. |
| [hooks/timing.lua](hooks/timing.lua) | Sharing state between `run_start` and `run_end`, and calling `jig.notify`. |
| [hooks/project.lua](hooks/project.lua) | Finding a jj or git project root using custom extension events (`project.resolve`). |
| [hooks/progress.lua](hooks/progress.lua) | Nudging an agent for a progress note using `ctx.history()` and `event.messages`. |
| [hooks/changed-files.lua](hooks/changed-files.lua) | Noting the files that changed since the model read them, using `tool_result`, `jig.fs.stat()`, and `event.messages`. |
| [hooks/auto-title.lua](hooks/auto-title.lua) | Generating a session title from the first prompt using `ctx.history()`, `jig.models.text()`, and `ctx.set("title", ...)`. |
| [hooks/idle-compact.lua](hooks/idle-compact.lua) | Compacting an idle agent when its context exceeds a threshold, using `ctx.usage()`, `ctx.after()`, and `ctx.compact()`. |
| [web/](web/README.md) | Documentation for the built-in browser UI (`jig web`) and [web/init.lua](web/init.lua), which registers a command-palette action (`web`) that launches `jig web --attach <session>`. |

Lua code in `init.lua` runs with the user's privileges outside the sandbox. Delegate file and command work to built-in tools through `ctx.tools`, as `strict_bash.lua` does, so the sandbox still applies.
