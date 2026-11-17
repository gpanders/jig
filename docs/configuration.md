# Configuration

jig reads `~/.config/jig/init.lua` (or `$XDG_CONFIG_HOME/jig/init.lua`) when it starts. Settings are plain fields on `jig`. They start with the defaults, so you change them with plain Lua.

```lua
jig.model = "workers-ai/kimi-k2.6"
jig.thinking = "high"
table.insert(jig.context, "CLAUDE.md")
table.insert(jig.prompt, "Answer in British English.")
```

Put modules beside `init.lua` and load them with `require`:

```lua
require("tools.now")   -- ~/.config/jig/tools/now.lua
```

`require` looks in `~/.local/share/jig` (or `$XDG_DATA_HOME/jig`) first, outside the config. So an `init.lua` that you share across machines can load a module that only some machines have:

```lua
if package.searchpath("local", package.path) then
  require("local")
end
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

The key goes in `Authorization: Bearer`, or in `x-api-key` for the Anthropic API. `credential_header` puts it in another header:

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
    claude = { id = "claude-opus-5.5", url = "anthropic/v1/messages", shape = "anthropic_messages" },
  },
}
```

`shape` names the API, on a provider or a model, the model's winning:

- `chat_completions`, the default: the OpenAI chat completions API.
- `anthropic_messages`: the Anthropic Messages API. jig sends `anthropic-version`, and a level other than `off` asks for adaptive thinking with the level's value as the effort.
- `openai_responses`: the OpenAI Responses API. The level's value is the reasoning effort, and jig asks for a summary of the reasoning.

Options for one shape go on a provider or a model, the model's fields winning:

- `chat_completions = { include_usage = true }` asks the server to send usage with the stream.
- `responses = { store = true }` lets the server keep each reply. The default is `false`: jig then asks for the reasoning encrypted and sends it back in the next request.

### Catalogs

A provider can get its models from a server. Without `parse`, jig reads the form of OpenAI `GET /models`, which most servers serve.

```lua
jig.providers["local-llm"] = {
  url = "http://localhost:8080/v1/chat/completions",
  catalog = { url = "../models" },
}
```

`parse` gets the decoded body and returns models as `models` holds them:

```lua
jig.providers["my-gateway"].catalog = {
  url = "https://models.example/list.json",
  parse = function(doc)
    local found = {}
    for _, m in ipairs(doc.models) do
      found[m.name] = { id = m.slug, context_window = m.context }
    end
    return found
  end,
}
```

- A catalog url with the origin of the provider gets its headers and its key. Another url gets only `catalog.headers`. jig does not follow a redirect.
- A model in `models` takes the place of a model of the catalog with the same name. The name alone of a model that is in `models` of one provider and in the catalog of another is the one in `models`.
- jig keeps the first 4096 models of a catalog. A provider whose name has `/`, `\` or `..` gets no catalog.
- jig keeps a copy in `~/.cache/jig/catalogs/` (or below `$XDG_CACHE_HOME`) and uses it at the start. It asks the server for a new one in the background.
- Without a copy, a prompt waits until the catalog comes, and the editor shows the download.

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
