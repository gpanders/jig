# Configuration

jig reads `~/.config/jig/init.lua` (or `$XDG_CONFIG_HOME/jig/init.lua`) when it starts. Settings are plain fields on `jig`. They start with the defaults, so you change them with plain Lua.

```lua
jig.model = "workers-ai/kimi-k2.6"
jig.thinking = "high"
table.insert(jig.context, "CLAUDE.md")
table.insert(jig.prompt, "Answer in British English.")
```

Put modules in `~/.config/jig/lua/` and load them with `require`:

```lua
require("tools.now")   -- ~/.config/jig/lua/tools/now.lua
```

## Model and thinking

```lua
jig.model = "workers-ai/deepseek-v4.1-flash"   -- provider/name
jig.model = "claude-opus-5.5"                  -- the name alone, when one provider has it
jig.thinking = "medium"                        -- off, low, medium, high, max
```

Once jig runs, writing `jig.model` switches the model, as ctrl+l does. Reading it gives the current one.

## Providers

```lua
jig.providers["local-llm"] = {
  url = "http://localhost:8080/v1/chat/completions",
  models = {
    qwen = { id = "qwen3-coder", context_window = 131072 },
  },
}
jig.model = "local-llm/qwen"
```

A provider holds no key. In `url` and `headers`, `${NAME}` is the variable `NAME`, and `${NAME:-text}` is `text` when `NAME` is not set or empty.

The key goes in `Authorization: Bearer`. `credential_header` puts it in another header:

```lua
credential_header = { name = "x-gateway-key" }                    -- the key alone
credential_header = { name = "authorization", scheme = "Bearer" } -- "Bearer <key>"
```

A gateway serves several APIs under one URL. Each model can have its own `url`, resolved against the provider's as a link is:

```lua
jig.providers["my-gateway"] = {
  url = "https://gateway.example/${GATEWAY_ID:-default}/",
  credential_header = { name = "x-gateway-key", scheme = "Bearer" },
  models = {
    llama = { id = "llama-4", url = "llama/v1/chat/completions" },
  },
}
```

`chat_completions = { include_usage = true }`, on a provider or a model, asks the server to send usage with the stream.

## Keys for providers

`jig.auth` says where the key of each provider comes from. jig tries the command, then `jig auth login`, then the variable.

```lua
jig.auth["local-llm"] = { command = "pass show local-llm" }
jig.auth["workers-ai"] = { env = "CLOUDFLARE_API_TOKEN" }
```

```sh
jig auth login local-llm    # keep a key in ~/.local/state/jig/auth.json
jig auth logout local-llm
```

## Context files

jig reads each file named in `jig.context` (default: `AGENTS.md`) from the config directory and from every directory from `/` down to the working directory, and puts them in the system prompt.

```lua
jig.context = { "AGENTS.md", "CLAUDE.md" }
```

## Skills

A skill is a folder with a `SKILL.md`:

```markdown
---
name: release
description: Cut a release of this project.
---
Steps: ...
```

The system prompt lists each skill's name and description. The model reads `SKILL.md` when a task matches. jig looks in `.agents/skills` in the project, `~/.local/share/jig/skills`, `~/.config/jig/skills` and `~/.agents/skills`, first match wins.

```lua
table.insert(jig.skills, 1, "~/work/skills")
```

## The system prompt

`jig.prompt` is a list of extra sections. It starts with one that tells the model where these docs are.

```lua
table.insert(jig.prompt, "Run `zig build test` before you say a change works.")
```

## Paths

`jig.paths` holds `config`, `sessions`, `program` and `docs`. Use them in sandbox rules, or to find files.

## Language server

For completion and checks in `init.lua`, point the Lua language server at the types, with the full path. In `~/.config/jig/.luarc.json`:

```json
{ "workspace.library": ["/home/you/.local/share/jig/types"] }
```
