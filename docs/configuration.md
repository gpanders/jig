# Configuration

jig reads `~/.config/jig/init.lua` (or `$XDG_CONFIG_HOME/jig/init.lua`) when it starts. Settings are plain fields on `jig`. They start with the defaults, so you change them with plain Lua.

```lua
jig.model = "local-llm/qwen"
jig.thinking = "high"
table.insert(jig.context, "CLAUDE.md")
table.insert(jig.prompt, "Answer in British English.")
```

Put modules beside `init.lua` and load them with `require`:

```lua
require("tools.now")   -- ~/.config/jig/tools/now.lua
```

`require` looks in `~/.local/share/jig/lua` (or `$XDG_DATA_HOME/jig/lua`) first, outside the config. So an `init.lua` that you share across machines can load a module that only some machines have:

```lua
if package.searchpath("local", package.path) then
  require("local")
end
```

Lua in jig has no `io` library, no `dofile` or `loadfile`, and no `os.execute`, `os.remove`, `os.rename`, `os.tmpname` or `os.exit`. Files and commands go through tools, which the sandbox limits.

## Model and thinking

```lua
jig.model = "local-llm/qwen"   -- provider/name
jig.model = "qwen"             -- the name alone, when one provider has it
jig.thinking = "medium"        -- off, low, medium, high, max
```

jig has no default model. Without one, it starts with the first model that can be used, in order of provider and model name. When the model named by `--model`, the session or `jig.model` cannot be used, jig says why and does the same. When no model can be used, jig takes no prompt until a catalog brings one.

Once jig runs, writing `jig.model` switches the model, as ctrl+l does. Reading it gives the current one, or `""` when no model can be used.

## Providers

jig comes with these providers. Each takes its key from `jig auth login <provider>`, or else from the variable under Key:

| Provider | Key | Other variables |
| --- | --- | --- |
| `cloudflare-ai-gateway` | `CLOUDFLARE_API_TOKEN` | `CLOUDFLARE_ACCOUNT_ID`, and `CLOUDFLARE_GATEWAY_ID` when the gateway is not `default` |
| `workers-ai` | `CLOUDFLARE_API_TOKEN` | `CLOUDFLARE_ACCOUNT_ID` |

Change one as any table, leave one out with `jig.providers["workers-ai"] = nil`, or add your own:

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

### Gateways

A gateway serves several APIs under one URL. Each model can have its own `url` and `shape`. The `url` is resolved against the provider's as a link is: `/v1/messages` keeps only the scheme, host and port of the provider's url, and `v1/messages` replaces what follows the last `/` of its path:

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

- `shape` is `chat_completions` (the default), `anthropic_messages` or `openai_responses`.
- `chat_completions = { include_usage = true }` asks the server for usage in the stream.
- `responses = { store = true }` lets the server keep replies, so jig sends only what came after the last one. The server still bills the whole input.
- These go on a provider or a model, and the model's win.
- `images = true` on a model says that it sees images, such as a screenshot that `read` gives. Models of `anthropic_messages` and `openai_responses` see them unless `images = false`, and models of `chat_completions` only with `images = true`. A model that does not see them reads a note in their place.

After HTTP 429 with a `Retry-After` of at most 30 seconds, jig waits and tries once more.

### Catalogs

A provider can get its models from a server. Its `url` is resolved as a model's is. jig reads the form of OpenAI `GET /models` unless `parse` reads another:

```lua
jig.providers["local-llm"] = {
  url = "http://localhost:8080/v1/chat/completions",
  catalog = { url = "../models" },
}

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

- A catalog gets the key and the headers of its provider only when it is at the same origin. Elsewhere it gets `catalog.headers`.
- A model of the catalog at another origin than its provider is left out.
- A model in `models` wins over one of the catalog with the same name.
- jig keeps a copy in `~/.cache/jig/catalogs/` and gets a new one in the background. Without a copy, the first prompt to one of its models waits for it.

## Keys for providers

`jig.auth` says where the key of each provider comes from. jig tries the command, then `jig auth login`, then the variable. A provider with neither an entry in `jig.auth` nor a key from `jig auth login` sends no key. A provider whose key is missing is left out, and jig says so only when you ask for one of its models. A command that fails or a token that expired gives a notice.

```lua
jig.auth["local-llm"] = { command = "pass show local-llm" }
jig.auth["my-gateway"] = { env = "GATEWAY_KEY" }
```

```sh
jig auth login local-llm    # keep a key in ~/.local/state/jig/auth.json
jig auth logout local-llm
```

## MCP servers

jig takes the tools of Model Context Protocol servers that it reaches over HTTP. The tool `search` of the server `work` is the tool `work__search`.

```lua

jig.mcp["work"] = {
  url = "http://localhost:8800/mcp",
  headers = { authorization = "Bearer ${WORK_TOKEN}" },   -- expanded as a provider url
  tools = { "search", "open_ticket" },                    -- default: all of them
}
```

jig connects to each server in the background when it starts. The first prompt waits up to 30 seconds for a server that still connects. A server that cannot be reached gives a notice, and the others go on. A call goes through the hooks as any call does, so a `tool_call` hook can ask before it runs.

Servers that run as a command, and servers that need OAuth, come later.

## Compaction

When the context of the last request is above the context window less `reserve`, jig asks the model for a summary of the older part of the conversation before the next request. The summary takes the place of that part, and the last `keep_recent` tokens stay as they were. jig also compacts once when a provider refuses a request because it is too long, and when you run the `compact` action ([keys](keys.md#actions)).

```lua
jig.compaction = {
  auto = true,                    -- false: only when asked
  reserve = 32000,                -- default 16384
  keep_recent = 10000,            -- default 20000
  model = "local-llm/qwen",       -- default: the model of the session
  thinking = "low",               -- default: the level of the session
  prompt = "Summarize the work so far as a list.",   -- default: jig's own
}
```

A model can set its own limits, which win over `jig.compaction`:

```lua
jig.providers["local-llm"].models.qwen.compaction = { reserve = 40000 }
```

The session file keeps the whole conversation, so a UI still shows all of it, with a line where it was compacted.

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

## Agents

The model can hand a task to a subagent with the `agent` tool. A subagent starts with an empty conversation and the prompt the model gives it, runs until it answers, and its last reply is the result of the call. Its calls show under the `agent` call. It cannot start another subagent. Several `agent` calls in one reply run at the same time. Esc interrupts them with the rest of the run.

jig has one agent, `general`, with the tools of the session. An agent is a Markdown file:

```markdown
---
name: reviewer
description: Reviews a change for bugs.
tools: read, bash
model: claude-sonnet-5.5
thinking: high
---
You review changes. Read the diff and the files it touches, and list the bugs you find.
```

The body is the start of its system prompt, in the place of jig's own. `description` tells the model when to use the agent. Without `name`, the file name names it. Without `tools`, `model` or `thinking`, it has those of the session. A file named `general` replaces the built-in one. The system prompt lists each agent's name and description.

jig looks in `.agents/agents` in the project, `~/.local/share/jig/agents`, `~/.config/jig/agents` and `~/.agents/agents`, first match wins.

```lua
table.insert(jig.agents, 1, "~/work/agents")
```

Each subagent's conversation goes to `<session id>/agents/<call id>.jsonl` beside the session file.

## The system prompt

`jig.prompt` is a list of extra sections. It starts with one that tells the model where these docs are.

```lua
table.insert(jig.prompt, "Run `zig build test` before you say a change works.")
```

## Paths

`jig.paths` holds `config`, `sessions`, `program` and `docs`. Use them in sandbox rules, or to find files.

## Language server

For completion and checks in `init.lua`, point the Lua language server at the types and at your modules in the data directory, with full paths. In `~/.config/jig/.luarc.json`:

```json
{
  "runtime.version": "Lua 5.5",
  "workspace.library": ["/home/you/.local/share/jig/types", "/home/you/.local/share/jig/lua"]
}
```
