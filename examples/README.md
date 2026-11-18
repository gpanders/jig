# Examples

Small Lua extensions that show how to use the `jig` table.

To use one, copy it to your config directory (`$XDG_CONFIG_HOME/jig`, or
`~/.config/jig`) and `require` it from your `init.lua`, as
[init.lua](init.lua) does. For completion and types in your
editor, see "Language server" in the configuration docs.

| File | Shows |
| --- | --- |
| [sandbox.lua](sandbox.lua) | Turning the sandbox on, with a policy to start from. |
| [footer.lua](footer.lua) | Adding the cache hit rate to the footer. |
| [timer.lua](timer.lua) | A widget that shows how long the run has gone on, and says when it goes stale. |
| [providers.lua](providers.lua) | Adding a provider and a command that reads its key. |
| [tools/now.lua](tools/now.lua) | The smallest tool. |
| [tools/todo.lua](tools/todo.lua) | Arguments, state kept between calls, a failure without an error, details for `render_result`, and `render_call`. |
| [tools/strict_bash.lua](tools/strict_bash.lua) | Replacing a built-in tool and running it through `ctx.tools`. |
| [tools/described_bash.lua](tools/described_bash.lua) | Extending a built-in tool's schema and prompt, and a `render_call` with a second value. |
| [hooks/guard.lua](hooks/guard.lua) | A `tool_call` hook that refuses some commands and tells the model why. |
| [hooks/redact.lua](hooks/redact.lua) | A `tool_result` hook that changes what the model reads. |
| [hooks/timing.lua](hooks/timing.lua) | Two hooks that share state, and `jig.notify`. |

Lua in your config runs with your rights, outside the sandbox. A tool that
does work for the model should hand it to a built-in tool, as
`strict_bash.lua` does, so the sandbox still applies.
