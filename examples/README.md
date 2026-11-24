# Examples

Small Lua modules demonstrating the `jig` API.

Copy any module to the configuration directory (`$XDG_CONFIG_HOME/jig`, default `~/.config/jig`). Load it with `require` from `init.lua`, as shown in [init.lua](init.lua). For editor completion and type checking, see [Paths and editor support](../docs/configuration.md#paths-and-editor-support).

| File | Demonstrates |
| --- | --- |
| [sandbox.lua](sandbox.lua) | Enabling the sandbox with a starter policy. |
| [chrome.lua](chrome.lua) | The default footer and editor borders of the TUI, made in Lua. |
| [footer.lua](footer.lua) | Adding the cache hit rate to the footer. |
| [timer.lua](timer.lua) | Showing elapsed run time in the editor border with `{ expires }`. |
| [providers.lua](providers.lua) | Adding a custom provider and a credential command. |
| [tools/now.lua](tools/now.lua) | A minimal tool with no arguments. |
| [tools/todo.lua](tools/todo.lua) | Tool arguments, module state, soft failures, `details`, `rendercall`, and `renderresult`. |
| [tools/strict_bash.lua](tools/strict_bash.lua) | Replacing a built-in tool and delegating through `ctx.tools`. |
| [tools/described_bash.lua](tools/described_bash.lua) | Extending a built-in tool's schema, prompt, and `rendercall`. |
| [hooks/guard.lua](hooks/guard.lua) | Blocking commands in a `tool_call` hook. |
| [hooks/redact.lua](hooks/redact.lua) | Redacting secrets in a `tool_result` hook. |
| [hooks/timing.lua](hooks/timing.lua) | Sharing state between `before_request` and `run_end`, and calling `jig.notify`. |

Lua code in `init.lua` runs with the user's privileges outside the sandbox. Delegate file and command work to built-in tools through `ctx.tools`, as `strict_bash.lua` does, so the sandbox still applies.
