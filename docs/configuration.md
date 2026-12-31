# Configuration

## Load configuration

Jig loads `$XDG_CONFIG_HOME/jig/init.lua` (default: `~/.config/jig/init.lua`) on startup. Settings are fields on the global `jig` table, initialized to their defaults. Edit them with Lua and restart Jig to apply startup settings.

```lua
jig.agents.default = { model = "local-llm/qwen", thinking = "high" }
table.insert(jig.resources.context, "CLAUDE.md")
jig.prompt.tests = "Run the tests before reporting a change as complete."
```

Structured settings (`jig.resources`, `jig.providers`, `jig.auth`, `jig.models.catalog`, `jig.transcription`, `jig.mcp`, `jig.agents`, `jig.compaction`, `jig.limits`, `jig.lua`, and `jig.sandbox`) reject unknown fields. If a top-level setting is invalid, Jig reports a notice and reverts that setting to its default. An invalid `jig.sandbox` instead activates a sandbox with no user rules. Assigning `nil` clears table and list settings (`jig.providers`, `jig.auth`, `jig.mcp`, `jig.resources` and its lists, `jig.agents`, `jig.prompt`) to empty. Assigning `nil` to `jig.limits` removes all limits. Assigning `nil` to `jig.transcription`, `jig.compaction`, or `jig.lua` resets it to its defaults. Assigning `nil` to `jig.models.catalog` disables model metadata.

Place extensions in separate `.lua` modules and load them with `require`:

```lua
require("tools.now")
```

For `tools.now`, `require` searches for `tools/now.lua` and `tools/now/init.lua`. It checks `$XDG_DATA_HOME/jig/extensions` (default: `~/.local/share/jig/extensions`) before the configuration directory. To load a machine-local module only when present, test for it first:

```lua
if package.searchpath("local", package.path) then
  require("local")
end
```

### Lua environment

Jig embeds Lua 5.5. It omits:

- The `io` library
- `package.loadlib` and C module searchers
- `os.execute`, `os.remove`, `os.rename`, `os.tmpname`, and `os.exit`

To read or write files or run commands from an extension, use the [library](library.md). Library functions run outside the sandbox. Tools acting for the model can call built-in tools through [`ctx.tools`](tools-and-hooks.md#call-other-tools) so the sandbox applies.

### Configure one session

`jig session start --lua <file>` (short form: `-l`) runs a Lua file after `init.lua`. `jig serve` accepts the same option. The file can use everything that `init.lua` can, including settings, tools, and hooks. With `--no-init`, Jig runs only the file.

```lua
jig.agents.default.tools = { "-write", "-edit" }
jig.agents.default.limits = { steps = 60 }
```

- The session does not start if the file cannot be read, or if the file or `init.lua` causes an error. The command prints each error and exits with status 1.
- A reload or restart runs the file again. Jig then reports errors as notices and keeps the session running.
- Jig does not save the option with the session. Pass it again when you resume the session with `jig session start --session <id>`.
- A relative path starts at the directory where you run the command, also with `--cwd`.

## Model and thinking

```lua
jig.agents.default = { model = "local-llm/qwen", thinking = "medium" }
```

The `model` and `thinking` of the [`default` agent](#child-agents) set the model and level that a new session starts with. Identify a model as `provider/name`. A bare `name` works when it is unambiguous. If one configured model and one or more catalog models share a bare name, the configured model wins.

Jig chooses the starting model in this order:

1. `--model` on the command line
2. Saved session selection (when resuming)
3. `model` of the `default` agent
4. First usable model, sorted by provider and model name

When `--model` names an unknown or ambiguous model for a new session, Jig exits and reports the known names. It starts anyway while a provider's catalog is still loading. In every other case, if a requested model cannot be used, Jig reports the reason and uses the next source. If no model is usable, Jig cannot send requests until a catalog supplies one.

Thinking levels are `off`, `low`, `medium` (default), `high`, and `max`. If a model does not support the requested level, Jig selects the next higher supported level. If no higher level is supported, Jig selects the highest lower level. A model without thinking uses `off`.

During a session, a callback reads its agent's selection from `ctx.agent.model` and `ctx.agent.thinking`. It changes them with `ctx.set("model", ...)` and `ctx.set("thinking", ...)`. See [Callback context](tools-and-hooks.md#callback-context).

## Providers

Jig includes six built-in providers:

| Provider | Credential variable | Endpoint variables |
| --- | --- | --- |
| `anthropic` | `ANTHROPIC_API_KEY` | |
| `openai` | `OPENAI_API_KEY` | |
| `google` | `GEMINI_API_KEY` | |
| `cloudflare-ai-gateway` | `CLOUDFLARE_API_TOKEN` | `CLOUDFLARE_ACCOUNT_ID`, `CLOUDFLARE_GATEWAY_ID` (default: `default`) |
| `workers-ai` | `CLOUDFLARE_API_TOKEN` | `CLOUDFLARE_ACCOUNT_ID` |
| `deepgram` | `DEEPGRAM_API_KEY` | |

`anthropic`, `openai`, and `google` list their models from the provider's model endpoint, so Jig holds no model list or price for them. Set the variable in the environment, or run `jig auth login <provider>` to store the credential. A provider whose credential is unset stays unavailable and Jig reports nothing about it.

Edit a built-in provider in `jig.providers`, remove it by setting it to `nil` (`jig.providers["workers-ai"] = nil`), or add a new provider:

```lua
jig.providers["local-llm"] = {
  url = "http://localhost:8080/v1/chat/completions",
  models = {
    qwen = { id = "qwen3-coder", context_window = 131072 },
  },
}
jig.agents.default = { model = "local-llm/qwen" }
```

### Provider fields

Only `url` is required. Define `models`, `catalog`, or both to expose models.

| Field | Description |
| --- | --- |
| `url` | HTTP, HTTPS, WS, or WSS endpoint URL. |
| `shape` | Request API: `chat_completions` (default), `anthropic_messages`, `openai_responses`, `gemini` (the `streamGenerateContent?alt=sse` endpoint), `openai_transcriptions` (the multipart audio transcriptions endpoint), `system_one` (the API of Clef classifiers), `gemini_decisions` (Gemini's decisions endpoint), or `deepgram_listen` (Deepgram's recorded audio endpoint, or a Deepgram transcription model on Workers AI). |
| `headers` | Table of HTTP header names and string values. |
| `credential_header` | `{ name = "...", scheme = "..." }`. Omit `scheme` to send the credential without a prefix. |
| `session_header` | Header name that carries the session ID. |
| `models` | Table mapping model names to [model definitions](#model-fields). |
| `catalog` | [Remote model list](#catalogs). |
| `chat_completions` | `{ include_usage = true }` requests token usage in the stream. `{ strict_tools = true }` enables `strict: true` for eligible tool schemas (default: `false`). |
| `responses` | `{ store = true }` lets the server store replies so Jig sends only subsequent messages (default: `false`). `{ strict_tools = false }` disables `strict: true` tool schemas (default: `true`). `{ websocket = true }` uses the Responses WebSocket endpoint instead of HTTP/SSE (default: `false`, enabled automatically for `ws://` and `wss://` URLs). |
| `anthropic` | `{ threads = true }` keeps the conversation in a message thread on the server, so Jig sends only new messages. Jig starts a new thread if the system prompt, the tools, the thinking level, or earlier messages change (default: `false`). `{ strict_tools = false }` disables `strict: true` tool schemas (default: `true`; schemas that cannot be made strict or exceed Anthropic's limits of 20 strict tools and 24 optional parameters stay non-strict). `{ eager_input_streaming = false }` disables `eager_input_streaming: true` on tool definitions (default: `true`). |
| `cache_ttl` | Default prompt cache TTL in seconds for models of this provider (used to pace idle cache warming while a UI is attached). |

URLs and header values expand variables:

- `${NAME}` expands to the value of the environment variable `NAME` (which may be empty). If `NAME` is unset, Jig uses the value that `jig auth login` stored for the provider. If neither is set, the entry is unavailable.
- `${NAME:-fallback}` expands to `fallback` when Jig finds no value for `NAME`, or when the value is empty.

By default, Jig sends the provider credential in `Authorization: Bearer <credential>`, in `x-api-key: <credential>` for `anthropic_messages`, in `x-goog-api-key: <credential>` for `gemini` and `gemini_decisions`, or in `Authorization: Token <credential>` for `deepgram_listen`. An explicit entry in `headers` with the same name (case-insensitive) takes precedence.

Jig automatically retries transient provider failures up to 3 times per request with exponential backoff and jitter (honoring numeric `Retry-After` headers and error-body retry delays up to 60 seconds). Retried failures include HTTP 408, 429, 500, 502-504, 520-524, and 529, transient transport or stream truncations (such as `HttpChunkTruncated`), idle timeouts, premature SSE stream endings, and transient SSE error events.

### Model fields

All model fields are optional.

| Field | Description |
| --- | --- |
| `id` | Model ID sent to the API. Default: the key in `models`. |
| `url` | Absolute URL or path relative to the provider `url`. Default: the provider `url`. |
| `shape` | Overrides the provider `shape` for this model. |
| `chat_completions`, `responses`, `anthropic` | Override the matching provider options field by field. |
| `levels` | Maps thinking levels (`off`, `low`, `medium`, `high`, `max`) to API values. Omit unsupported levels. For `anthropic_messages`, `off` sets `thinking.type` (such as `"disabled"` or `"between_tools"`). Other levels set adaptive thinking effort. For `gemini`, values set `thinkingLevel`. |
| `context_window` | Context window in tokens. Default: `0` (unknown). |
| `max_output` | Output limit in tokens. Default: `16384`. |
| `compaction` | Overrides `reserve`, `keep_recent`, or both for this model. |
| `cost` | Prices in USD per million tokens: `{ input, output, cache_read, cache_write }`. Omitted fields count as `0`. |
| `cache_ttl` | Prompt cache TTL in seconds. Inherits the provider's `cache_ttl` when omitted, or defaults by API shape (`300` for Anthropic, OpenAI Responses, and Chat Completions; `1200` for Gemini). Set to `0` to disable idle cache warming for this model. |
| `images` | Default: `false`. Set to `true` if the model accepts images. Otherwise Jig sends a placeholder. |

Use per-model URLs and shapes for a gateway that serves multiple APIs:

```lua
jig.providers["my-gateway"] = {
  url = "https://gateway.example/${GATEWAY_ID:-default}/",
  credential_header = { name = "x-gateway-key", scheme = "Bearer" },
  models = {
    llama = { id = "llama-4", url = "llama/v1/chat/completions" },
    claude = { id = "claude-opus-5.5", url = "anthropic/v1/messages", shape = "anthropic_messages" },
    gemini = { url = "google/v1beta/models/gemini-4:streamGenerateContent?alt=sse", shape = "gemini" },
  },
}
jig.auth["my-gateway"] = { env = "GATEWAY_KEY" }
```

Relative model URLs resolve against the provider URL. A URL starting with `/` replaces the provider path. A relative path without a leading `/` replaces the text after the last `/`, so keep a trailing `/` on a base directory. Query parameters on the provider URL are not preserved. An absolute model URL can send provider headers and credentials to another origin. Use only trusted destinations.

### Catalogs

Set `catalog.url` to load models from a remote endpoint. Relative URLs resolve against the provider `url`. By default, Jig parses the OpenAI `GET /models` response (`{ data = { { id = "..." } } }`) and uses each `id` as both model name and API ID. For a provider with `shape = "gemini"`, the default reads `{ models = { { name = "models/<id>", ... } } }`, keeps the models that support `generateContent`, and sends each request to the model's `streamGenerateContent` endpoint. Both defaults read the limits and prices that some servers add.

```lua
jig.providers["local-llm"] = {
  url = "http://localhost:8080/v1/chat/completions",
  catalog = { url = "../models" },
}
```

For another JSON format, provide `parse(doc, catalog)`. It must return within 500 ms. Unlike other callbacks, `parse` receives no `ctx`: it receives the decoded JSON document and a read-only view of the global model catalog from `jig.models.catalog`, and returns a table of model names to model definitions:

```lua
jig.providers["my-gateway"].catalog = {
  url = "https://models.example/list.json",
  parse = function(doc, catalog)
    local models = {}
    for _, entry in ipairs(doc.models) do
      local base = catalog.anthropic and catalog.anthropic[entry.slug]
      models[entry.name] = {
        id = entry.slug,
        context_window = entry.context or (base and base.context_window),
      }
    end
    return models
  end,
}
```

`catalog[provider]` returns a table of text-capable models (`{ [id] = { id, context_window, max_output, cost, images, reasoning, levels, cache_ttl } }`) or `nil`, and `pairs(catalog)` iterates across providers. It is populated lazily from whatever `jig.models.catalog` provides and is valid only during the `parse` call. When `jig.models.catalog` refreshes with new data, Jig re-runs custom provider `parse` functions against the updated catalog.

Catalog rules:

- `catalog.headers` are sent with the catalog request. Jig adds provider headers and credentials only when the catalog URL has the same origin (scheme, host, and port) as the provider `url`.
- Set `catalog.credential = true` to send the provider credential to a catalog URL at another origin. Jig does not send the provider headers there.
- If a provider sends a credential, custom headers, or a session header, Jig excludes catalog models whose resolved URL points to a different origin.
- A model in `models` takes precedence over a catalog model with the same name.
- Jig caches catalogs in `$XDG_CACHE_HOME/jig/catalogs` (default: `~/.cache/jig/catalogs`) and refreshes them in the background. Without a cached copy, the first prompt to a catalog model waits for the download.

### Model metadata

Many providers list model ids without their limits or prices. Jig fills those fields from a global catalog in `jig.models.catalog`, which defaults to `https://models.dev/api.json`:

```lua
jig.models.catalog = {
  url = "https://models.dev/api.json",
  headers = { ["x-key"] = "${METADATA_KEY}" },
}
jig.models.catalog = nil -- disable
```

Jig reads the models.dev form: providers by name, each with models by id, each with `limit.context`, `limit.output`, `cost.input`, `cost.output`, `cost.cache_read`, `cost.cache_write`, `modalities.input`, `modalities.output`, `reasoning`, and `reasoning_options`. A custom `parse(doc)` returns models by name as in a [catalog](#catalogs). A name of the form `provider/id` sets the provider, and a name without a `/` matches any provider.

The global catalog fills only missing fields: `cost`, `context_window`, `max_output`, `images`, `cache_ttl`, and `levels`. A value from a built-in provider, the provider's own catalog, or `init.lua` always wins. A model that the metadata marks as reasoning takes the default levels of its API shape. Jig leaves out a remote model whose metadata lists no text output, such as an embedding or speech model. A model that the metadata does not list stays available.

Jig keeps a copy in `$XDG_CACHE_HOME/jig/catalogs/models-dev.json` with its ETag and refreshes it in the background. A fetch, timeout, or HTTP failure keeps the copy that Jig has and reports nothing. Jig asks for the global catalog only when at least one provider is usable, so a session without a credential makes no request. Jig reports an error only when a `parse` function of yours fails.

## Transcription

`jig.transcription` configures voice-prompt transcription. Jig initializes it as a table so global and per-project configuration files can append vocabulary terms to `jig.transcription.terms`:

```lua
jig.transcription.model = nil -- automatic (default)
jig.transcription.model = "openai/gpt-4o-transcribe" -- pin a specific model
jig.transcription.model = false -- reject voice prompts
jig.transcription.language = "en"
table.insert(jig.transcription.terms, "Jig")
table.insert(jig.transcription.terms, "libvaxis")
jig.transcription.prompt = "Software engineering discussion."
```

| Field | Description |
| --- | --- |
| `model` | `nil` (default) selects `gpt-4o-transcribe` when available, and otherwise the first available transcription model. A string pins a specific transcription model. `false` rejects voice prompts. |
| `language` | Optional default ISO-639-1 language hint for voice prompts (such as `"en"`). |
| `terms` | List of domain or project vocabulary terms passed to the transcription provider. `deepgram_listen` sends trimmed, deduplicated terms as repeated `keyterm` query parameters (up to 100). `openai_transcriptions` joins trimmed, deduplicated terms with `", "` in the `prompt` field. |
| `prompt` | Optional free-text hint for prompt-capable transcription models (`openai_transcriptions`). When both `prompt` and `terms` are set, Jig appends the terms on a new line after `prompt`. |

The built-in transcription models are `gpt-4o-transcribe`, `gpt-4o-mini-transcribe`, and `whisper-1` of `openai`, and `nova-3` of `workers-ai` and `deepgram`. A model is available when its provider has a credential.

The `set_transcription_model` action ("Switch transcription model") selects another available transcription model for the session. The session file records the selection, which replaces `jig.transcription.model` when the session is resumed, unless that is `false`. If the selected model becomes unavailable, Jig rejects prompts that have audio until you select another model. Changing `language`, `terms`, or `prompt` applies on in-place reload without restarting the core.

## Provider credentials

`jig.auth` configures where each provider gets its credential. Providers hold no secrets directly. Jig checks sources in this order:

1. `command`: a program and its arguments, run outside the sandbox (30-second timeout in the background). Jig does not use a shell. To run a shell command, run the shell, as in `{ "/bin/sh", "-c", "pass show llm | head -n 1" }`. Commands run in the background on startup and on reload. Requests and catalog fetches for that provider wait until its command finishes. Its trimmed standard output is the credential. If a command fails, Jig reports a notice and retries it on the next request instead of checking later sources. If the provider rejects a request with HTTP 401, Jig re-runs the command once and retries the request.
2. Stored credential: saved by `jig auth login <provider>` in `$XDG_STATE_HOME/jig/auth.json` (default: `~/.local/state/jig/auth.json`). Remove it with `jig auth logout <provider>`. If a stored OAuth token is expired, Jig reports a notice and does not check later sources.
3. `env`: a non-empty environment variable name.

```lua
jig.auth["local-llm"] = { command = { "pass", "show", "local-llm" } }
jig.auth["my-gateway"] = { env = "GATEWAY_KEY" }
```

If `jig.auth.<provider>.command` is set, `jig auth login <provider>` runs that command interactively (inheriting standard input and standard error, with no timeout) and validates its credential output without modifying `auth.json`. Otherwise, `jig auth login <provider>` prompts for the key and then prompts once for each `${NAME}` in the provider URL and headers:

- Jig shows what you type for a value in the URL, such as an account ID. It hides what you type for the key and for values in headers.
- An empty answer stores nothing for that value. A `${NAME:-fallback}` then uses its fallback.
- An empty key with at least one value stores only the values. Use this when the key comes from `env`.
- A new login replaces everything stored for the provider.

`jig auth login` loads `init.lua`, so it also works for providers that `init.lua` defines. It writes errors in `init.lua` to standard error.

A provider with no `jig.auth` entry and no stored credential sends no credential. A provider whose required credential is missing is unavailable. Jig reports the reason if one of its models is selected.

## TLS certificates

Jig verifies HTTPS servers against the operating system's root certificates. To trust more roots, set `SSL_CERT_FILE` to a PEM file. Jig adds the certificates from that file to the system roots. Set `SSL_CERT_FILE` for a TLS-intercepting proxy, such as a corporate gateway.

```sh
SSL_CERT_FILE="$HOME/certs/gateway.pem" jig
```

## Proxies

Jig reads the proxy for HTTP, HTTPS, and WebSocket connections from the environment when it starts:

- `HTTPS_PROXY`: the proxy for `https://` and `wss://` URLs.
- `HTTP_PROXY`: the proxy for `http://` and `ws://` URLs.
- `ALL_PROXY`: the proxy for both, if the more specific variable is not set.
- `NO_PROXY`: a comma-separated list of hosts that connect directly. An entry also matches the subdomains of its host and can end with a port. `*` matches every host.

```sh
HTTPS_PROXY="http://user:password@proxy.example.com:3128" NO_PROXY="internal.example.com" jig
```

The lowercase name of a variable takes precedence. `localhost` and loopback addresses always connect directly.

A proxy URL starts with `http://`, which can be left out. The proxy must allow `CONNECT` requests. Jig does not support SOCKS proxies or proxies that use HTTPS themselves. If a variable contains such a URL, connections through it fail with `UnsupportedProxy`.

## MCP servers

Configure Model Context Protocol (MCP) servers in `jig.mcp`. Jig supports HTTP and HTTPS servers (with OAuth 2.1) and local stdio servers. Lua scripts call `jig.tools.work.search` for the `search` tool on server `work`. Use `"work.search"` in hooks and Lua agent settings. The TUI and the web UI show it as `work.search`. Characters outside `A-Z`, `a-z`, `0-9`, `_`, and `-` become `_`. Names are truncated to 64 characters. Jig parses MCP tool `annotations` (`title`, `readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`) and exposes them on `jig.tools[name]`. When the model calls an MCP tool directly, it also receives the PNG, JPEG, GIF, and WebP images in the result, up to 5 MB each.

In both an extension callback and a foreground `lua` script, a successful call returns the server’s `structuredContent` object when present. Otherwise it returns the `content` list. For example:

- If the first block contains `hello`, then `result[1].text` is `"hello"`.
- If the first block contains the JSON text `[1]`, then `result[1].text` is the string `"[1]"`. Use `jig.json.decode` to parse that string.
- An image block has `result[1].type == "image"` when it comes first.

When the server reports `isError = true`, the call returns `nil` and an error message.

The Lua stubs show the type from the tool's `outputSchema`. Without one, they show the type of a `content` list or a table. In a script, the `data` of an image or audio item and the `blob` of a resource are opaque values. Print or return an image, or a table that contains it, to send it to the model. Extension calls through `jig.tools` and `ctx.tools` omit `data` and `blob`. Background calls also omit these fields. MCP tools default to `lua` visibility so they are called through the `lua` tool without adding their full schemas to direct tool calls.

Each MCP server needs a unique tool namespace. After replacing unsupported characters with underscores, the server name must fit in 61 bytes. It cannot end in an underscore or contain two consecutive underscores. If the name conflicts with a registered tool or namespace, Jig skips that server and reports a notice. Rename its key in `jig.mcp` to resolve the conflict. If two server names normalize to the same namespace, the first in alphabetical order wins.

Jig refreshes the tool catalogs of connected MCP servers without restarting the core in four ways:

- Servers that emit `notifications/tools/list_changed` on stdio or an active HTTP response stream trigger a background refresh for that server.
- An in-place reload refreshes the connected MCP servers and reconnects failed servers in the background.
- The built-in `mcp_refresh` action refreshes all connected servers or one selected server.
- Lua scripts in the `lua` tool can call `jig.catalog.refresh(prefix?)` to refresh MCP servers and update `jig.catalog` and `jig.tools` within the same script.

The built-in `mcp_connect` action connects to one selected server, or to all servers that are not connected. For a stdio server, it starts the command.

By default, the `lua` tool lists each MCP namespace and its tool count. Set `collapse = false` on an HTTP or stdio server to include each callable tool's Lua signature. This setting leaves visibility unchanged.

### HTTP servers and OAuth 2.1

```lua
jig.mcp["docs"] = {
  url = "https://mcp.example.com/mcp",
}

jig.mcp["work"] = {
  url = "http://localhost:8800/mcp",
  headers = { authorization = "Bearer ${WORK_TOKEN}" },
  tools = { "search", "open_ticket" },
}
```

- `url` is required for HTTP servers and supports `${NAME}` environment expansion.
- `headers` is optional and supports environment expansion. An explicit `Authorization` header disables OAuth for that server.
- `oauth` is optional: `{ client_id?, client_secret?, scopes? }`. Without it, Jig uses Dynamic Client Registration and server-advertised scopes. `client_secret` supports `${NAME}` expansion.
- `tools` is an optional list of raw server tool names to expose. Omit it to expose all tools, or set `tools = jig.json.array()` to expose none.
- `events` is an optional list of raw server event names to expose, independent of `tools`. Omit it to expose all events, or set `events = jig.json.array()` to expose none.
- `visibility` sets where the server's tools are offered: `"lua"` (default), `"both"`, `"direct"`, or `"deferred"`.
- `description` is an optional summary of what the server provides. When omitted, Jig falls back to the `instructions` that the server returns when Jig connects. When the server's tools are offered, Jig includes this text (capped at 4 KiB) under `# tools` in the system prompt.
- `icon` is an optional opaque UI icon name inherited by every tool registered from this server.
- `defer` sets when Jig connects to the server. With `true` (default), Jig connects when an agent first calls one of its tools. With `false`, Jig connects at startup. See [Startup and hooks](#startup-and-hooks).
- `connect_timeout` is the number of seconds that Jig waits for a connection to the server (default 60). It does not include the time for a login and does not limit tool calls.

Run `jig auth login mcp:<server>` to authenticate a server configured in `init.lua` from the command line. The command prints the login URL and opens it in the browser that `BROWSER` specifies, or in the default browser. You can also start Jig directly. If an HTTP server returns HTTP 401 without a static `Authorization` header, Jig starts a localhost callback listener and emits a notice with the login URL. Jig does not open a browser automatically. Prompts do not wait while login is pending, and tool calls against the server return `disconnected (authentication required)` until login finishes. The login listener times out after 300 seconds. If the server was connected before, the next tool call starts a new login. If a server returns HTTP 403 with `insufficient_scope`, Jig emits a notice prompting you to run `jig auth login mcp:<server>`. After you complete login, Jig stores credentials in `auth.json` under the server's canonical resource URL, connects the server, and refreshes tokens automatically. Remove stored credentials with `jig auth logout mcp:<server>`.

### Stdio servers

```lua
jig.mcp["github"] = {
  command = { "github-mcp-server", "stdio" },
  env = { GITHUB_TOKEN = "${GITHUB_TOKEN}" },
  sandbox = false,
}
```

- `command` is required for stdio servers and must be a non-empty list of strings. Do not set both `url` and `command`.
- `env` is optional and supports `${NAME}` expansion. When `jig.sandbox` is set, the sandbox policy filters inherited variables. Jig always passes the variables in `env`. Without a sandbox, the full parent environment is inherited.
- `cwd` sets the server's working directory. Relative paths resolve from the session working directory. Omit it to use the session working directory.
- `sandbox` configures sandboxing when `jig.sandbox` is enabled. Omit it or set `true` to inherit the agent's sandbox policy. Pass a sandbox rules table to add server-specific rules. Set `sandbox = false` to disable sandboxing for the server. When `jig.sandbox` is `nil`, stdio servers run unsandboxed. On platforms without kernel sandbox support, stdio servers run without a kernel sandbox, while `env` filtering still applies when `jig.sandbox` is set.
- `tools`, `events`, `visibility`, `defer`, `connect_timeout`, and `description` work the same way as for HTTP servers. Increase `connect_timeout` if the command downloads packages before it starts the server.

If a stdio server exits during a session, Jig shows any buffered standard error to the user as a notice (without sending it to the model) and restarts the server on the next request, such as a tool call (stopping after 3 consecutive startup failures). On shutdown, Jig closes standard input, sends `SIGTERM`, and then sends `SIGKILL` if the process stays alive.

### Events

An MCP server can offer events, such as "a pipeline finished". Jig adds one tool for each event type that a server lists. The tool's name is `watch_` followed by the event's name, so server `ci`'s `pipeline.finished` event becomes the tool `ci.watch_pipeline_finished`. The event's input schema defines the tool's parameters. Use the server setting `events` to filter exposed event types by raw event name, such as `events = { "pipeline.finished" }`.

A call waits for the next event and returns it. It waits inline by default and runs as a [background job](tools-and-hooks.md#background-calls) when `background` is true. When running in the background, the agent receives the result when the event arrives, you can stop the job like any other, and a parent agent waits while the job is running.

A script or an extension can pass a function after the arguments. The call then stays open, and Jig calls the function for each item:

```lua
local status, err = jig.tools.ci.watch_pipeline_finished({ id = 42 }, function(event)
  if event.type == "active" then
    local pipeline = assert(jig.tools.ci.pipeline({ id = 42 }))
    if pipeline.status ~= "running" then return pipeline.status end
    return
  end
  return event.data.status
end)
```

An item is one of these tables:

| `type` | Fields | When |
| --- | --- | --- |
| `"active"` | `truncated` | The server delivers events from now on. The first item has `truncated = false`. A later one has `truncated = true` and means that events may be lost. |
| `"event"` | `eventId`, `name`, `timestamp`, `data` | An event occurred. |

- An event from before the call is not delivered. Check the current state when you receive an `active` item, as the example does.
- A value other than `nil` ends the call and becomes its result. An error also ends the call.
- The function can call other tools. Jig keeps up to 256 events or 4 MiB while it runs. If more arrive, Jig drops them and sends an `active` item with `truncated = true`.
- The script waits for the call. To let the agent continue, run the `lua` tool with `background = true` and `timeout = 0`. A call with a function cannot set `background = true`.
- Without a function, a call returns an `active` item only if it has `truncated = true`.

Jig reconnects after network errors, server restarts, and token refreshes, and continues from the last event when the server supports it. A call returns `nil` and the server's message if the server refuses the arguments, withdraws access, or no longer offers the event. If Jig restarts, a background call continues from its last position. A background wrapper that forwards each step through `ctx.tools.<server>.watch_<event>.advance` resumes from its saved state. A script or callback wait stops, and the agent is notified.

Events are data from the server and can contain text from other people. Do not treat them as instructions. Event tools require MCP version 2026-07-28 and an event type with push or poll delivery. Jig does not support webhook delivery. Jig omits event types without push or poll delivery. It shows a warning only when the `events` setting lists the event.

### Startup and hooks

Jig saves each server's tool list in `$XDG_CACHE_HOME/jig/mcp` (default: `~/.cache/jig/mcp`). In later sessions, Jig offers the saved tools at startup without connecting to the server or starting its command. The first call to one of the tools connects to the server and then runs. If the server requires a login, Jig shows the login notice at that time. If the connection fails, the call returns the error, and the next call tries again.

After that first connection, Jig updates the saved list in the background. The current session keeps the tools that it already offers, so that the prompt cache stays valid. To use new tools in the current session, run `mcp_refresh` after the server is connected. It also updates the saved list. Jig ignores a saved list after you change the server's `url`, `headers`, `oauth`, `command`, `env`, or `cwd`. `jig auth logout mcp:<server>` deletes it.

Jig connects at startup to servers without a saved list and to servers with `defer = false`. It connects in the background. A request waits up to 5 seconds for pending connections, and the UI shows "Connecting to MCP servers" during the wait. If a server takes longer, Jig sends the request without that server's tools and does not wait again. Later requests include the tools once the server connects. Servers waiting on interactive OAuth login do not block prompts. If a server fails to connect, Jig reports a notice and continues with available tools. Jig uses MCP version 2026-07-28 with servers that support it and starts a session with `initialize` for older servers. To determine which version a server supports, Jig sends `server/discover` first. For HTTP servers, no reply within 10 seconds falls back to `initialize`. For stdio servers, Jig sends `initialize` after 2 seconds while keeping `server/discover` open so slow-starting servers still negotiate 2026-07-28. If an HTTP server answers HTTP 404 to a request with a session ID, Jig starts a new session and sends the request once more. MCP tool calls run through the same [hooks](tools-and-hooks.md#hooks) as built-in and Lua tools.

## Compaction

Compaction replaces older conversation messages with a summary in future requests while keeping recent messages unchanged. The session file retains the full conversation. The transcript marks where compaction occurred.

Compaction runs in three cases:

- Automatically before the next request when `auto` is `true`, the model has a non-zero `context_window`, and the estimated context size exceeds `context_window - reserve`.
- Automatically once if a provider rejects a request for exceeding the context limit.
- Manually through the [`compact` action](keys.md#core-actions).

| Field in `jig.compaction` | Default | Description |
| --- | --- | --- |
| `auto` | `true` | Enable or disable automatic compaction. |
| `reserve` | `16384` | Tokens kept free below the model's `context_window`. |
| `keep_recent` | `20000` | Target number of recent tokens kept verbatim. |
| `model` | Session model | Model used to write the summary. |
| `thinking` | Session level | Thinking level used to write the summary. |
| `prompt` | Built-in prompt | Custom instructions for writing the summary. |

For a model with a small context window, Jig lowers both values: `reserve` to at most half of the window, and `keep_recent` to at most half of the rest.

Override `reserve` or `keep_recent` per model:

```lua
jig.providers["local-llm"].models.qwen.compaction = {
  reserve = 40000,
  keep_recent = 10000,
}
```

## Context files and system prompt

Every agent finds the same context files and skills. For each filename in `jig.resources.context` (default: `{ "AGENTS.md" }`), Jig checks the configuration directory and every directory from `/` down to the working directory. Matching files are added to the system prompt. Jig checks them on each request, so edits apply on the next request. Files larger than 256 KiB are truncated.

`jig.prompt` stores system prompt sections by name, using the same format as `event.prompt` in [`step_start`](tools-and-hooks.md#step_start-and-step_end). Jig includes these sections on every step, so changes apply on the next step. Naming a section `jig` is an error because `jig` is reserved for Jig's built-in sections (including installed documentation paths).

```lua
table.insert(jig.resources.context, "CLAUDE.md")
jig.prompt.tests = "Run `zig build test` before reporting a change as complete."
```

## Skills and child agents

Jig searches these directories in order. The first match for a given name wins.

| Priority | Default `jig.resources.skills` | Child agent directories |
| --- | --- | --- |
| 1 | `.agents/skills` | `.agents/agents` |
| 2 | `$XDG_DATA_HOME/jig/skills` | `$XDG_DATA_HOME/jig/agents` |
| 3 | `$XDG_CONFIG_HOME/jig/skills` | `$XDG_CONFIG_HOME/jig/agents` |
| 4 | `~/.agents/skills` | `~/.agents/agents` |

Default data and configuration directories are `~/.local/share` and `~/.config`. Entries in `jig.resources.skills` may be absolute paths, paths starting with `~/`, or paths relative to the working directory. Prepend a directory so that it has higher priority:

```lua
table.insert(jig.resources.skills, 1, "~/work/skills")
```

### Skills

Place each skill in its own directory with a `SKILL.md` file:

```markdown
---
name: release
description: Prepare a release of this project.
---
Run the release checks and report the results before creating a tag.
```

The system prompt lists each skill's name and description, grouped into global skills first and project skills second. The model loads a skill by name with the `skill` tool when a task matches. If `name` is omitted, Jig uses the directory name.

### Child agents

The model starts a child agent with the `agent__spawn` tool. The call returns at once. The child agent runs in the background with an empty conversation. The task comes to the child agent as a message from its starter. The call continues in the background as a job of the starter. When the child agent becomes quiescent, the job ends with its last reply and starts a turn of the starter. A child agent stays in the tree after its work ends. A later message or prompt runs it again with its history. Several child agents can run at once. `esc` interrupts the focused TUI pane's agent. A child agent's calls and replies appear in its own transcript, not its parent's. The TUI's "Switch agent" command (`ctrl+s>a`) switches the focused pane to another agent so `esc` can interrupt it. Interrupting ends only that agent's turn. Its jobs and the child agents it started keep running. Stopping an agent ends the turn of the agent and of every busy agent below it, and stops their jobs. Stopping a job that waits for a child agent stops that agent and its jobs. A restart waits for the next safe point while a child agent runs. Switching sessions in the TUI leaves the current core running. An agent can start child agents when its tools include `agent__spawn` and it is below the depth limit. The `agent__interrupt` tool ends the turn of the calling agent or an agent below it. It returns the prompts that were in that agent's queue.

Agents send each other messages with the `agent__message` tool. `to` is an agent ID or a list of IDs. The root agent's ID is the session ID, and a child agent's ID is `<session id>/<n>`. Any tool or Lua parameter that accepts an agent ID also accepts `/<n>` as shorthand for `<session id>/<n>` (`/0` for the root). The recipient's model receives the message in `<message from-agent="ID">` tags, where `ID` is the sender's agent ID. The tags are not a security boundary, because a message's text can contain tags of its own. A message to a running agent waits for its next request. With `interrupt = true`, the message ends the recipient's current step so the recipient reads it at once. An agent may interrupt only agents below it. A message to a quiescent agent runs it again with its history. A message to an agent below the sender continues in the background as a job of the sender. The job ends when the recipient becomes quiescent. The job's result is the recipient's last reply. When a job of the sender already waits for a busy recipient, the message joins that job. A message to any other agent makes no job. A post from Lua's `ctx.post` makes no job. After the user interrupts or stops an agent, the agent is held until the user prompts it again. A message to a held agent opens no job, and the agent reads it with that prompt. The message goes to every recipient or to none. The result has one line for each recipient.

An agent is quiescent when it has no turn, no running background jobs, and no input that would start a turn. A tree is quiescent when every agent in it is quiescent.

A job belongs to the agent receiving its result. While a job waits for a child agent, its owner is not quiescent. An agent can also run with no job waiting for it. The agents above it can then be quiescent while it runs:

| How the agent starts to run | Recipient of the last reply | Job |
| --- | --- | --- |
| `agent__spawn`, or `agent__message` to an agent below the sender | The calling agent | Yes |
| The user prompts it | The user, in its transcript | No |
| `ctx.spawn` or `ctx.post` | Lua code that calls `ctx.wait` | No |

Every agent primitive is exposed across the model tools, Lua `ctx`, and attached UIs:

| Primitive | Model tool | Lua `ctx` | User / UI |
| --- | --- | --- | --- |
| Spawn a child agent | `agent__spawn` | `ctx.spawn(options)` | — |
| Send a prompt or message | `agent__message` | `ctx.post(options)` | Type a prompt in the agent's pane |
| Wait until quiescent | End the turn for `job_end`, or `jig.tools.job.wait` in Lua | `ctx.wait(agent)` | View the agent's pane |
| Interrupt a turn | `agent__interrupt` or `agent__message` with `interrupt = true` | `ctx.interrupt(options?)` or `ctx.post` with `delivery = "interrupt"` | `interrupt` (`esc`, `ctrl+c`) or `send_now` (`alt+enter`) |
| Stop an agent and its jobs | `job__stop` on the job of the call | `ctx.stop(options?)` | `stop` action in the command palette |

Define a child agent as a Markdown file of at most 256 KiB. Jig shows a notice for a larger or unreadable file. This example is `.agents/agents/reviewer.md`:

```markdown
---
name: reviewer
description: Review a change for bugs.
tools: read, bash
model: local-llm/qwen
thinking: high
---
Read the diff and the affected files. List bugs with file names and line numbers.
```

- `name` defaults to the filename without `.md`.
- `description` states when the model should use the child agent. It is required, either in the file or in `jig.agents`. Jig leaves out an agent without one and reports a notice.
- `tools` accepts a comma-separated list or YAML list of registered tool names. A list of only `+name` and `-name` entries changes the tools that the agent would otherwise get: `+name` adds a tool and `-name` removes one. For example, `tools: -agent.spawn` selects the parent agent's tools without `agent.spawn`. A list with any plain name replaces them. Its `+name` and `-name` entries then apply in order.
- `model` and `thinking` set the model and level. If a specified `model` is unavailable, the `agent__spawn` call fails.
- The Markdown body replaces Jig's base prompt for that child agent.

All fields except `name` and `description` are optional. An agent that leaves one unset takes the value that its parent agent has when the agent starts. The parent's model and level are the ones it runs with at that time. The root agent has no parent. For a field that it leaves unset, it uses all session tools, the session's model and level, or Jig's base prompt.

Jig provides one built-in agent named `default` with the base prompt and all session tools. The session runs it as the root agent. The `agent__spawn` tool starts it when a call names no agent. Define an agent named `default` to change it. Its fields then apply to the root agent. It needs no description. Its `model` and `thinking` set the model and level that a new session starts with. A model picked while the session runs replaces them. A switch to a session in another directory uses that directory's `default` when the session has no saved model and level.

The `agent__spawn` tool puts a short text before each task. The text states that another agent started the child agent and that the other agent receives only its last reply.

`jig.agents` sets agents by name in `init.lua`. `jig.agents.default` starts as an empty table, so Lua can set fields on it directly or assign a new table. It accepts the same fields as a Markdown file, with `tools` as a list and `prompt` in place of the body. A field in `jig.agents` overrides that field in the agent's file or in the built-in agent. A `tools` list of only `+name` and `-name` entries changes the file's list instead. A name with no file adds an agent, which needs a `description`.

```lua
jig.agents.default = { tools = { "read", "bash", "agent.spawn", "agent.message", "agent.interrupt" } }
jig.agents.reviewer = {
  description = "Review a change for bugs.",
  tools = { "read", "bash" },
  prompt = "List bugs with file names and line numbers.",
}
```

#### Work limits

`limits` in `jig.agents.<name>` or `ctx.spawn` limits an agent's work:

| Field in `limits` | Description |
| --- | --- |
| `steps` | Maximum number of steps. A step is one model request with its reply and tool calls. Retried requests and compaction do not count. |
| `time` | Maximum time in seconds. |
| `cost` | Maximum cost in USD, including the agents below it. Compaction counts. Models without a price do not count. |

```lua
jig.agents.scout = { description = "Find code.", limits = { steps = 20, time = 300, cost = 0.5 } }
```

The limits apply from the time the agent becomes busy until it is quiescent. The next prompt starts the count again. So does a core restart. A step that is in progress at the step limit completes. Jig checks the cost before each step of the agent and of the agents below it, so the total can pass `cost` by the steps that are in progress. When the agent reaches a limit, it stops as if by `ctx.stop`: its turn, its jobs, and the busy agents below it stop.

A field that `ctx.spawn` sets replaces that field in the agent definition. Agents below an agent do not inherit its limits. Limits on `default` also apply to the root agent.

#### Ephemeral and hidden agents

`ctx.spawn` has two options for agents that do background work:

```lua
local child = assert(ctx.spawn({ title = "Triage", prompt = text, ephemeral = true, hidden = true }))
local ended = assert(ctx.wait(child.agent))
```

Jig removes an `ephemeral` agent, and the agents below it, when all of these are true:

- They are quiescent and their `agent_quiescent` hooks have ended.
- The callback that called `ctx.spawn` has ended. Until then, `ctx.wait` returns the result.
- No UI shows them.

Jig does not save their conversations, so they do not resume with the session. Their usage counts toward the nearest agent above them that is not ephemeral. Surfaces they create belong to the session and remain available after they leave. Their numbers are not used again. A restart waits for their work to end. A forced restart ends it.

A `hidden` agent, and the agents below it, run as usual but do not appear among the other agents in the TUI and the web UI. To see them, select "Show N hidden agents…" at the end of the agent picker, or "N hidden" under the session in the web UI's sidebar. Hidden agents that are not ephemeral stay hidden when the session resumes.

#### Session limits

| Field in `jig.limits` | Default | Description |
| --- | --- | --- |
| `depth` | `2` | How many levels of child agents the root agent can have below it. An agent at this depth does not get the `agent__spawn` tool. `0` turns off all `agent__*` tools; `nil` removes the limit. |
| `agents` | `64` | Maximum active (non-quiescent) child agents in the session tree. Quiescent children do not count toward this limit. `nil` removes the limit. |
| `jobs` | `64` | Maximum running background jobs across the session. `nil` removes the limit. |
| `idle` | `14400` (4 hours), or `nil` with `--no-session` | Seconds after which an idle session stops. The minimum is `1`. `nil` removes the limit. |

A session is idle while no UI is attached and no turn, background job, queued prompt, or dialog is active. Clients that only request status or subscribe to events do not keep it running, and neither do `jig.after` and `jig.every` timers. The time while the computer sleeps does not count. A saved session resumes when you open it again or run `jig session start --session ID`. A session started with `--no-session` loses its conversation when it stops.

When session saving is active, Jig writes each child agent's conversation to `<session id>/agents/<number>.jsonl` beside the session file. Child agents get the numbers 1, 2, 3 and so on in each session. A number whose file exists is skipped. `agent__spawn` returns the child agent's ID at once. Resuming a session restores its saved child agents as quiescent agents that you or the model can inspect or message. A child agent's ID is `<session id>/<number>`.

### Lua

`jig.lua` sets resource limits for the built-in `lua` tool:

| Field in `jig.lua` | Default | Description |
| --- | --- | --- |
| `memory` | `67108864` | Memory cap in bytes for one throwaway `lua` VM (64 MiB). |
| `output_bytes` | `51200` | Maximum bytes captured from `print` and return values (50 KiB). |
| `output_lines` | `2000` | Maximum lines captured from `print` and return values. |
| `calls` | `200` | Maximum nested tool calls allowed in one `lua` script. |
| `model_calls` | `50` | Maximum `jig.models.*` calls allowed in one `lua` script. |
| `store_bytes` | `8388608` | Maximum total bytes that `jig.store` accepts in a session (8 MiB). |

## Paths and editor support

`jig.paths` provides seven read-only directory and file paths: `config`, `sessions`, `program`, `docs`, `data`, `state`, and `socket`. `data` is `$XDG_DATA_HOME/jig` (default: `~/.local/share/jig`), where extensions can keep their own data. `state` is `$XDG_STATE_HOME/jig` (default: `~/.local/state/jig`), where extensions can keep runtime state and logs. `socket` is the core's listening Unix socket path, populated once the core is listening (`nil` during `init.lua`). Any path Jig cannot determine is `nil`.

For Lua language server completion and type checking, add the installed `types` directory and extensions directory to `~/.config/jig/.luarc.json` using absolute paths:

```json
{
  "runtime.version": "Lua 5.5",
  "workspace.library": [
    "/home/you/.local/share/jig/types",
    "/home/you/.local/share/jig/extensions"
  ]
}
```
