# Examples

Small Lua extensions that show the patterns of the `jig` table. A test loads
all of them (`src/extension.zig`), so they work with the jig of this commit.

To use one, copy the `lua` directory to your config directory
(`$XDG_CONFIG_HOME/jig`, or `~/.config/jig`) and `require` the example from
your `init.lua`, as [init.lua](init.lua) does. For completion and types in your
editor, add `<prefix>/share/jig/types` (`zig-out/share/jig/types` in a build
tree) to the `workspace.library` of the Lua language server.

| File | Shows |
| --- | --- |
| [sandbox.lua](lua/sandbox.lua) | Turning the sandbox on, with a policy to start from. |
| [tools/now.lua](lua/tools/now.lua) | The smallest tool. |
| [tools/todo.lua](lua/tools/todo.lua) | Arguments, state kept between calls, `render_call` and `render_result`. |
| [tools/strict_bash.lua](lua/tools/strict_bash.lua) | Replacing a built-in tool and running it through `ctx.previous`. |
| [hooks/guard.lua](lua/hooks/guard.lua) | A `tool_call` hook that refuses some commands and tells the model why. |
| [hooks/redact.lua](lua/hooks/redact.lua) | A `tool_result` hook that changes what the model reads. |
| [hooks/project_rules.lua](lua/hooks/project_rules.lua) | A `before_request` hook that adds to the system prompt. |
| [hooks/timing.lua](lua/hooks/timing.lua) | Two hooks that share state, and `jig.notify`. |

Lua in your config runs with your rights, outside the sandbox. A tool that
does work for the model should hand it to a built-in tool, as
`strict_bash.lua` does, so the sandbox still applies.
