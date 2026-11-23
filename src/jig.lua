---@meta
-- The `jig` table used by init.lua. `zig build` installs this file as
-- share/jig/types/jig.lua below the prefix. Add that directory to
-- `workspace.library` for the Lua language server.

---@class jig
jig = {}

---@class jig.Context First argument to callbacks invoked by Jig (except `catalog.parse`).
---@field now number Unix time in seconds (with fraction).
---@field cwd string Working directory of the session.
---@field session? string Session ID, or nil during init.lua or without a session.
---@field model? string Active model as `provider/name` (selected model outside a run, or nil if none is usable).
---@field thinking? "off"|"low"|"medium"|"high"|"max" Active thinking level for `model`, or nil if the model does not support thinking.

---@class jig.RenderContext: jig.Context
---@field tools table<string, jig.ToolMethods> Tools callable in this scope, by name. Unavailable tools are nil. The tool's own name refers to the tool it replaced.

---@class jig.ToolContext: jig.RenderContext
---@field activity fun(text: string) Displays `text` in place of "Working" until the run ends. Does nothing in subagents. Raises an error if called after `execute` returns.

---@class jig.ToolMethods Tool helpers exposed via `ctx.tools`.
---@field execute fun(args: table?): string?, string?, any? Runs the tool and returns its text, failure message and JSON-encoded details. Does not raise on tool failure. Calling a replaced tool runs it directly without re-running hooks. Calling a different tool runs through hooks without showing it in the UI. Raises an error inside `rendercall` and `renderresult`.
---@field rendercall fun(args: table?): jig.Segment?, jig.Segment? Returns the row text and expanded text for `args` (as span lists for built-in tools, or the Lua renderer's return values for Lua tools). If the tool has no `rendercall`, returns the raw arguments.
---@field renderresult fun(result: { text: string, details: any? }): jig.Segment?, jig.Segment? Returns the summary and expanded text for `result` (as span lists for built-in tools, or the Lua renderer's return values for Lua tools). If the tool has no `renderresult`, returns nil and the result text.

---@class jig.Tool
---@field name string Tool name. Reusing an existing name replaces that tool.
---@field description? string Tool description sent to the model.
---@field prompt? string[] Markdown guideline lines added as bullets to the system prompt while registered.
---@field parameters? table JSON Schema object for tool arguments.
---@field actions? jig.ToolAction[] Interactive actions available while the call runs (keys and hints). Using the replaced tool's name forwards its actions in the same order when invoked via `ctx.tools`.
---@field read_only? boolean Whether this tool does not modify state. Consecutive read-only calls in one reply run concurrently unless the tool declares `actions`. Default: false.
---@field execute fun(ctx: jig.ToolContext, args: table): string?, string?, any? Returns output text for the model, an optional failure message (sent instead of text), and optional UI-only details (any `jig.json.encode`-able value). Raising an error produces a failed result with a traceback.
---@field rendercall? fun(ctx: jig.RenderContext, args: table): jig.Segment?, jig.Segment? Formats a tool call for the UI, returning collapsed row text and expanded text. Row text appears after the tool name. Expanded text appears above the result when expanded. Returning nil for row text hides the call, its result and any subagent calls it starts. Replacement tools inherit the replaced tool's `rendercall` if omitted; other tools show raw arguments.
---@field renderresult? fun(ctx: jig.RenderContext, result: { text: string, details: any? }): jig.Segment?, jig.Segment? Formats a tool result for the UI. Returns summary and expanded text. A plain string summary uses the muted role. Runs even when `execute` returns `nil, err`, so check `result.details` before indexing it. If omitted on a replacement tool, inherits the replaced tool's `renderresult`. Otherwise, the expanded call shows the result text.

---Registers a tool for the model. Only available during init.
---@param tool jig.Tool
function jig.tool(tool) end

---System prompt section: a string, or a table with array lines and named
---subsections. Top-level sections render as `<section>` tags and nested
---subsections render as Markdown headings.
---@alias jig.Section string|table<string|integer, jig.Section>

---@class jig.event.Tool Tool definition sent to the model for one request.
---@field description string
---@field parameters table JSON Schema object for tool arguments.
---@field prompt string[] Guidelines added to the system prompt.

---@class jig.event.BeforeRequest
---@field prompt table<string, jig.Section> System prompt sections for the request. `jig` contains Jig's own sections: lines are the base prompt and subsections are `agents`, `context`, `directory`, `docs`, `sandbox` and `skills`. After hooks run, Jig adds `tools` to `jig`.
---@field tools table<string, jig.event.Tool> Offered tools keyed by name. Set a tool to nil to omit it from the request. Hooks cannot add new tools.

---@class jig.Call
---@field name string
---@field args? table

---@class jig.event.ToolCall: jig.Call

---@class jig.event.ToolResult
---@field call jig.Call
---@field text string Replacing `text` resets summary, details, and images.
---@field is_error boolean

---@class jig.event.RunEnd

---@class jig.event.UiAttach Attaching UI metadata and options.
---@field name string UI name (e.g. `"tui"`).
---@field options table UI-specific options table (e.g. `jig.ui.TuiOptions` for the TUI).

---Adds a hook during init. Hooks run in registration order. Mutate `event` to
---change the outcome; each hook sees changes from earlier hooks.
---
---`before_request` can edit sections in `event.prompt` and tools in
---`event.tools` for one request.
---`tool_call` can return a string reason to block the call, or a dialog
---handle to wait for user input. A cancelled dialog or failing callback blocks
---the call.
---`tool_result` can change `event.text` and `event.is_error`.
---A failing `tool_call` hook blocks the call. A failing `tool_result` hook
---withholds the result. Both omit the error message from their notice.
---After an interrupt, Jig stops long `tool_result` hooks and withholds the
---result. Errors in other hooks make no change.
---`run_end` runs when a top-level prompt run or manual compaction ends. It
---does not run for subagents.
---`ui_attach` runs when a UI attaches and can change `event.options`.
---@overload fun(event: "before_request", hook: fun(ctx: jig.Context, event: jig.event.BeforeRequest))
---@overload fun(event: "tool_call", hook: fun(ctx: jig.Context, event: jig.event.ToolCall): (string|jig.Overlay)?)
---@overload fun(event: "tool_result", hook: fun(ctx: jig.Context, event: jig.event.ToolResult))
---@overload fun(event: "run_end", hook: fun(ctx: jig.Context, event: jig.event.RunEnd))
---@overload fun(event: "ui_attach", hook: fun(ctx: jig.Context, event: jig.event.UiAttach))
---@param event "before_request"|"tool_call"|"tool_result"|"run_end"|"ui_attach"
---@param hook function
function jig.on(event, hook) end

---Shows one line to the user.
---@param text string
---@param level? "info"|"error" The default is "info".
function jig.notify(text, level) end

---@class jig.Levels Provider values for each thinking level. Omit unsupported levels. For "anthropic_messages", non-`off` values set adaptive thinking effort; `off` is not sent.
---@field off? string
---@field low? string
---@field medium? string
---@field high? string
---@field max? string

---@class jig.Cost In USD per million tokens.
---@field input? number
---@field output? number
---@field cache_read? number
---@field cache_write? number

---@class jig.ChatCompletionsOptions Options of the chat completions API. A field that is left out is left to the server.
---@field include_usage? boolean Asks the server to send usage with the stream.

---@class jig.ResponsesOptions Options of the OpenAI Responses API.
---@field store? boolean Lets the server keep the reply. Default: false (thinking is sent back encrypted in each request).

---@class jig.AnthropicOptions Options of the Anthropic Messages API.
---@field threads? boolean Keeps the conversation in a message thread on the server, so that each request sends only the new messages. Default: false.

---@class jig.Model
---@field id? string The name the provider knows the model by. The default is the name of the model.
---@field url? string Endpoint URL for the model, resolved against the provider's URL: `"/v1/messages"` replaces the path while `"v1/messages"` replaces the segment after the last "/". Expands environment variables like the provider URL. Drops any provider query string. Defaults to the provider URL.
---@field shape? jig.Shape The default is the shape of the provider.
---@field chat_completions? jig.ChatCompletionsOptions Wins over the options of the provider, field by field.
---@field responses? jig.ResponsesOptions Wins over the options of the provider, field by field.
---@field anthropic? jig.AnthropicOptions Wins over the options of the provider, field by field.
---@field levels? jig.Levels
---@field context_window? integer In tokens.
---@field max_output? integer Maximum output tokens per reply. Default: 16384.
---@field compaction? { reserve?: integer, keep_recent?: integer } Wins over `jig.compaction` for this model, field by field.
---@field cost? jig.Cost
---@field images? boolean Whether the model accepts images (such as screenshots from `read`). Defaults to false, sending a text note instead.

---@alias jig.Shape
---| "chat_completions" # The OpenAI chat completions API.
---| "anthropic_messages" # The Anthropic Messages API. The credential goes in an `x-api-key` header by default.
---| "openai_responses" # The OpenAI Responses API.

---@class jig.Provider
---@field shape? jig.Shape The shape of a model without one of its own. The default is "chat_completions".
---@field url string Provider URL. `${NAME}` expands environment variable NAME; `${NAME:-text}` falls back to `text` when unset or empty.
---@field session_header? string The header that carries the id of the session.
---@field headers? table<string, string> A value is expanded as `url` is.
---@field credential_header? jig.CredentialHeader Where the credential goes. The default is an `Authorization: Bearer` header, or the header of the shape. A header in `headers` with the same name wins.
---@field chat_completions? jig.ChatCompletionsOptions
---@field responses? jig.ResponsesOptions
---@field anthropic? jig.AnthropicOptions
---@field models? table<string, jig.Model> The models by name. One here takes the place of a model of the catalog with the same name.
---@field catalog? jig.Catalog Where more models come from.

---@class jig.CredentialHeader
---@field name string
---@field scheme? string Comes before the credential, with a space, as "Bearer" does. Without it, the header holds the credential alone.

---@class jig.Catalog A remote list of models. Jig caches a copy on startup and refreshes it in the background.
---@field url string Catalog URL, resolved and expanded against the provider URL. Same-origin URLs receive the provider's headers and credentials.
---@field headers? table<string, string> Sent with the request, expanded as the headers of the provider.
---@field parse? fun(doc: any): table<string, jig.Model> Makes the models of the decoded body. The default reads `{ data = { { id = ... } } }`, the form of OpenAI `GET /models`.

---@class jig.SandboxPaths
---@field allow? string[] Path patterns to open.
---@field deny? string[] Path patterns to close.

---@class jig.SandboxRules
---A path pattern is absolute, relative to `~`, or relative to the working
---directory. `*` and `?` match within one path segment and `**` matches across
---segments. Every pattern covers everything below a matched path.
---Rule precedence:
---1. Fixed system rules (such as `auth.json`).
---2. Longer resolved absolute path before the first wildcard.
---3. Command rules over base rules on equal prefix length.
---4. Deny over allow on equal prefix length and rank.
---By default, reads are allowed and writes are denied except `/dev/null`.
---@field read? jig.SandboxPaths
---@field write? jig.SandboxPaths
---@field network? "open"|"none" Default: "open".
---@field env? { allow?: string[] } Additional environment variables passed to commands (supports `*`, `?`, and `**`), beyond PATH, HOME, TMPDIR, LANG, the seven POSIX LC_* variables, and JIG_SESSION_ID, JIG_MODEL, and JIG_THINKING.

---@class jig.SandboxRun Details passed to a per-command sandbox callback.
---@field command string Command name.
---@field args string[] Arguments after the command name.
---@field cwd string Command's working directory.
---@field call? integer Tool call ID when started from `bash`, or nil when unset.

---@alias jig.SandboxCallbackDecision
---| jig.SandboxDecision
---| jig.Overlay # Pauses until the overlay closes. Runs with base rules if allowed. Canceling or running without a UI denies the command.
---| { [1]: jig.Overlay, [2]?: jig.SandboxRules } # Pauses until the overlay closes. Runs with these rules merged with the base policy if allowed. Canceling or running without a UI denies the command.

---@class jig.Sandbox: jig.SandboxRules
---@field commands? table<string, jig.SandboxDecision|fun(ctx: jig.Context, run: jig.SandboxRun): jig.SandboxCallbackDecision?> Per-command rules by command name. A function decides each time the command starts, may yield on waiting calls, and returns a decision, an overlay handle, `{ overlay, rules }`, or nil for base rules.

---@alias jig.SandboxDecision
---| jig.SandboxRules # Rules merged with the base policy. On equal prefix length, command rules override base rules.
---| "deny" # Rejects the command.
---| { [1]: "deny", [2]?: { reason?: string } } # Rejects the command and sends `reason` to the model.
---| "ask" # Prompts the user and runs with base rules if allowed.
---| { [1]: "ask", [2]?: jig.SandboxRules } # Prompts the user and runs with these rules merged with the base policy if allowed.

-- Data settings. Jig sets them to their defaults before init.lua runs and
-- reads them after, so plain Lua edits apply.

---Context file names read from the configuration directory and every directory
---from `/` down to the working directory.
---@type string[]
jig.context = { "AGENTS.md" }

---Skill search directories, highest priority first. `~/` expands to the home
---directory. Relative paths resolve from the working directory. Defaults to
---`.agents/skills`, `$XDG_DATA_HOME/jig/skills`, `$XDG_CONFIG_HOME/jig/skills`
---and `~/.agents/skills`.
---@type string[]
jig.skills = {}

---Subagent search directories, highest priority first, as for `jig.skills`.
---Each Markdown file defines a subagent for the `agent` tool. Defaults to
---`.agents/agents`, `$XDG_DATA_HOME/jig/agents`, `$XDG_CONFIG_HOME/jig/agents`,
---and `~/.agents/agents`.
---@type string[]
jig.agents = {}

---@class jig.Compaction
---@field auto boolean Compact by itself when the context of the last request is above the context window less `reserve`.
---@field reserve integer Tokens kept free below the context window.
---@field keep_recent integer Tokens at the end of the conversation that stay word for word.
---@field model? string The model that writes the summary. The default is the model of the session.
---@field thinking? "off"|"low"|"medium"|"high"|"max" The level of `model`. The default is the level of the session.
---@field prompt? string Replaces the instructions that ask for the summary.

---When and how a summary takes the place of the older part of the
---conversation. A model can set its own `reserve` and `keep_recent`.
---@type jig.Compaction
jig.compaction = { auto = true, reserve = 16384, keep_recent = 20000 }

---@class jig.McpOAuth OAuth 2.1 client overrides for an HTTP MCP server.
---@field client_id? string Pre-registered OAuth client ID. Skips Dynamic Client Registration.
---@field client_secret? string OAuth client secret. Expands `${NAME}`.
---@field scopes? string[] OAuth scopes to request instead of server-advertised defaults.

---@class jig.McpServer Model Context Protocol server over HTTP or stdio. Tools are named `<server>__<tool>`.
---@field url? string HTTP/HTTPS endpoint URL. Mutually exclusive with `command`. Expands `${NAME}`.
---@field headers? table<string, string> Extra HTTP headers for HTTP servers. Values expand `${NAME}`. An explicit `Authorization` header disables OAuth.
---@field oauth? jig.McpOAuth OAuth 2.1 overrides for HTTP servers.
---@field command? string[] Command and arguments for a stdio server. Mutually exclusive with `url`.
---@field env? table<string, string> Extra environment variables for stdio servers. Values expand `${NAME}`. Always passed even when sandboxed.
---@field cwd? string Working directory for a stdio server. Relative paths resolve from the session working directory. Defaults to the session working directory.
---@field sandbox? boolean|jig.SandboxRules Sandbox override for a stdio server when `jig.sandbox` is active. Defaults to the agent sandbox. `false` disables sandboxing.
---@field tools? string[] Raw server tool names to expose. Default exposes all tools.

---MCP servers by name. Jig connects in the background on startup. The first
---prompt waits up to 30 seconds for pending connections. Servers waiting on
---interactive OAuth login do not block prompts.
---@type table<string, jig.McpServer>
jig.mcp = {}

---Sandbox policy, or nil to disable the sandbox (default). When enabled, reads
---are allowed, writes are denied except `/dev/null`, and `auth.json` is closed
---to both reads and writes. A write deny also blocks renaming or removing
---ancestor directories above the denied path on macOS. Any invalid non-nil
---value activates a sandbox with no user rules.
---@type jig.Sandbox?
jig.sandbox = nil

---Providers by name, initialized with the built-in providers. Providers hold
---no credentials directly.
---@type table<string, jig.Provider>
jig.providers = {}

---@class jig.Auth Credential source for a provider. `jig auth login` stores a
---credential in `auth.json`. Precedence: `command`, then `auth.json`, then
---`env`.
---@field command? string Shell command whose stdout is the credential, such as `pass show cloud`. Runs once per core outside the sandbox.
---@field env? string Environment variable holding the credential.

---Provider credential sources by provider name. A provider with no entry here
---and no stored credential sends no credential. A provider with a missing
---required credential is unavailable.
---@type table<string, jig.Auth>
jig.auth = { ["workers-ai"] = { env = "CLOUDFLARE_API_TOKEN" }, ["cloudflare-ai-gateway"] = { env = "CLOUDFLARE_API_TOKEN" } }

---Model selection: `"provider/name"`, or bare `"name"` when unambiguous. In
---init.lua, sets the starting model for new sessions. When empty or
---unavailable, Jig uses the first usable model by provider and name. At
---runtime, returns the active model (or `""` when none is usable). Assigning
---selects a model and raises an error if unknown.
---@type string
jig.model = ""

---Thinking level. If the active model does not support the requested level,
---Jig selects the next higher supported level, or the highest lower level if
---none is higher. Reading returns the active level. Writing at runtime raises
---an error when no model is usable.
---@type "off"|"low"|"medium"|"high"|"max"
jig.thinking = "medium"

---Custom system prompt sections added to every request. Naming a section `jig`
---is an error because `jig` is reserved for Jig's built-in sections.
---@type table<string, jig.Section>
jig.prompt = {}

---@class jig.Attrs How a span looks. A UI gives each role its colors.
---@field role? "normal"|"muted"|"accent"|"added"|"removed"|"warning"|"error"|"hint"
---@field bold? boolean
---@field italic? boolean
---@field spinner? number A spinner in place of the text, with a new frame every `spinner` seconds. Each line of the text is a frame. `jig.ui.spinner()` makes one.
---@field gutter? boolean Non-content prefix on a line (such as a line number). Wrapped lines align after it. Selection omits it.

---@alias jig.Span string|{ [1]: string, [2]: jig.Attrs? } A piece of text: plain, or `{ "text", { bold = true } }`.

---@alias jig.Segment string|jig.Span[] One piece of a row: a text, or a list of spans.

---@class jig.Usage Session token and cost usage.
---@field input integer Uncached prompt tokens.
---@field output integer Reply tokens, including thinking tokens.
---@field cache_read integer Prompt tokens served from cache.
---@field cache_write integer Prompt tokens written to cache.
---@field cost number Total cost in USD at current configured prices (excludes unpriced models).
---@field unpriced integer Count of used models without configured prices.
---@field models table<string, jig.ModelUsage> Per-model usage keyed by `provider/name`, including subagents.
---@field cache_hit? number Fraction of prompt tokens served from cache (0 to 1), or nil if none sent.
---@field context? { tokens: integer, window: integer } Current conversation token count and model context window, or nil if unknown.

---@class jig.ModelUsage Token and cost usage for a single model.
---@field input integer
---@field output integer
---@field cache_read integer
---@field cache_write integer
---@field cost? number In USD. Nil when the model has no price.

---Cumulative session token and cost usage.
---@return jig.Usage
function jig.usage() end

---@class jig.UiContext: jig.Context Session context passed to `jig.ui` widget callbacks.
---@field model string "provider/name". Empty when no model can be used.
---@field thinking? "off"|"low"|"medium"|"high"|"max" Active thinking level. Nil for a model without thinking.
---@field home? string The home directory of the user. Nil when it is unknown.
---@field activity? { text: string, progress?: integer } Current core activity (such as "Working" during a run), with optional percent progress. Nil when idle. Brief activities are debounced; once shown, an activity stays visible briefly.
---@field usage jig.Usage Same structure as `jig.usage()`.
---@field actions jig.Action[] Currently available actions (without `trigger`), ordered as: running tool actions, `recall`, then `interrupt` (while running) or `compact` (while idle with a model).

---@class jig.Borders
---@field top? jig.Segment[]
---@field bottom? jig.Segment[]

-- Widget functions on `jig.ui` return segments for the UI to lay out. A
-- terminal distributes segments evenly across each row, so two segments align
-- to the left and right edges. Jig calls these functions whenever a field of
-- `ctx` other than `now` changes, so they must not depend on external mutable
-- state. To refresh on a timer, return `{ expires = time }` as a second value.
-- Jig calls the function again then, after at least 0.1 seconds. Each function
-- starts as Jig's default and returns every segment as a list of spans. Assign
-- a new function to replace it, or wrap the previous one to extend it.
jig.ui = {}

---Rows of the footer, each a list of segments. Jig's default footer puts the
---working directory on the first row and usage/model info on the second row.
---@param ctx jig.UiContext
---@return jig.Segment[][]
---@return jig.Expiry?
function jig.ui.footer(ctx) end

---Editor borders, each a list of segments. A terminal fills each border with
---"─" and keeps one cell of "─" at each end. Include leading and trailing
---spaces in segment text. Jig's default top border shows the activity spinner
---and label on the left (with `(N%)` when progress is known) and bound action
---hints on the right.
---@param ctx jig.UiContext
---@return jig.Borders
---@return jig.Expiry?
function jig.ui.editor(ctx) end

---@class jig.Expiry
---@field expires? number When to call the function again, in Unix time in seconds.

---@class jig.Item An item of a list: a string, or a table.
---@field label string
---@field detail? string Shown after the label, muted.
---@field value? any Submitted value for this item. Defaults to the label.

---@class jig.Widget A widget. Any other child of a widget, a string, a span or a segment, is text that wraps.
---@field kind "list"|"field"|"column"|"row"|"box"

---@class jig.Event User interaction event from an overlay.
---@field kind "submit"|"cancel" A cancel (esc) closes the overlay.
---@field overlay jig.Overlay
---@field widget? jig.Widget The widget that submitted.
---@field value? any The value of the item that a list submitted, or the text of a field.

---@class jig.Overlay Handle for an open overlay.
---@field id integer
---@field update fun(self: jig.Overlay, tree: jig.Widget|jig.Segment, opts?: { place?: "center"|"top"|"bottom", width?: integer|string, height?: integer|string }) Replaces the widget tree, keeping state of matching widgets in the same positions. Omitting `opts` resets `place`, `width`, and `height` to their defaults.
---@field close fun(self: jig.Overlay) Closes the overlay.

---@class jig.OverlayOptions
---@field place? "center"|"top"|"bottom" The default is "center".
---@field width? integer|string Cells, or a part of the screen such as "60%", the default.
---@field height? integer|string Cells or a part of the screen. The default fits the widgets.
---@field on? fun(ctx: jig.Context, event: jig.Event): string? Handles overlay events. Its return value on close becomes the answer to a `tool_call` hook or `jig.sandbox.commands` callback awaiting the overlay.

---Opens an overlay above others with focus. Typing and navigation happen in
---the UI. `on` receives submit and cancel events. Without an attached UI, the
---overlay cancels immediately. A `tool_call` hook or `jig.sandbox.commands`
---callback may return the handle to wait for user input.
---@param tree jig.Widget|jig.Segment
---@param opts? jig.OverlayOptions
---@return jig.Overlay
function jig.ui.open(tree, opts) end

---Items to move through with the arrow keys and pick with enter.
---@param list { items: (string|jig.Item)[], filter?: boolean, selected?: integer } `filter`: typing narrows the items. `selected`: the item that starts selected, from 1.
---@return jig.Widget
function jig.ui.list(list) end

---One line to type in.
---@param field { value?: string, placeholder?: string }
---@return jig.Widget
function jig.ui.field(field) end

---Its children from top to bottom.
---@param column (jig.Widget|jig.Segment)[]
---@return jig.Widget
function jig.ui.column(column) end

---Its children side by side, with equal room.
---@param row (jig.Widget|jig.Segment)[]
---@return jig.Widget
function jig.ui.row(row) end

---A border with a title around one child.
---@param box { title?: string, [1]: jig.Widget|jig.Segment }
---@return jig.Widget
function jig.ui.box(box) end

---Opens a filterable list dialog. `opts` and `fn` are optional (`select(items, fn)` is accepted). `fn` receives the selected item's value, or nil on cancel.
---@overload fun(items: (string|jig.Item)[], fn?: fun(ctx: jig.Context, value: any): string?): jig.Overlay
---@param items (string|jig.Item)[]
---@param opts? { title?: string, selected?: integer }
---@param fn? fun(ctx: jig.Context, value: any): string?
---@return jig.Overlay
function jig.ui.select(items, opts, fn) end

---Opens a yes/no confirmation dialog with No selected. `fn` receives true for yes, or false for no or cancel. If `fn` is omitted, selecting No returns `"the user said no"`.
---@param text jig.Segment
---@param fn? fun(ctx: jig.Context, yes: boolean): string?
---@return jig.Overlay
function jig.ui.confirm(text, fn) end

---Opens a single-line text input dialog. `opts` and `fn` are optional (`ask(prompt, fn)` is accepted). `fn` receives the entered text, or nil on cancel.
---@overload fun(prompt: string, fn?: fun(ctx: jig.Context, text: string?): string?): jig.Overlay
---@param prompt string
---@param opts? { value?: string, placeholder?: string }
---@param fn? fun(ctx: jig.Context, text: string?): string?
---@return jig.Overlay
function jig.ui.ask(prompt, opts, fn) end

---Returns an animated spinner span cycling through `frames` every `interval`
---seconds (from 0.05 to 60). Uses Jig's default spinner when omitted. `..`
---concatenates it with strings, spans, or segments into a segment.
---@param opts? { frames?: string[], interval?: number }
---@return jig.Span
function jig.ui.spinner(opts) end

---@class jig.Action An action that can run now.
---@field name string Such as "interrupt", or "bash.background" for an action of a tool.
---@field label string Human-readable label in lowercase.
---@field key? string The newest key bound to it, such as "esc". Nil when none is.
---@field trigger? fun(): boolean Runs it. Returns false when it cannot run any more. Only in `jig.actions`.

---Currently available core and tool actions, read-only: `interrupt` while a
---run is active, `recall` while prompts are queued, `compact` while idle with
---a usable model, and running tool actions under the tool's name (such as
---`jig.actions.bash.background`).
---@type table<string, jig.Action|table<string, jig.Action>>
jig.actions = {}

---Binds a key: modifiers and one key joined by "+", such as
---"ctrl+shift+r", "alt+b" or "esc", in any case and order. A key can have
---multiple bindings: the newest active binding handles it. Unhandled keys go
---to the editor.
---
---The action is an action of a UI, named "ui:action" (such as
---"tui:submit"), a core action ("interrupt", "recall", or "compact", which
---takes `{ instructions = "..." }`), a tool action ("bash.stop",
---"bash.background"), or a function that receives `args` and always handles
---its key. A UI binds the default keys of its actions when it attaches,
---before these bindings.
---@param key string
---@param action string|fun(ctx: jig.Context, args: table?)
---@param args? table
function jig.bind(key, action, args) end

---Removes all bindings for `key`, or only bindings to the named `action`. A UI
---that attaches later does not bind them either.
---@param key string
---@param action? string
function jig.unbind(key, action) end

---Returns every binding, Jig's defaults first and newest last. The default
---keys of a UI are in it once the UI attaches.
---@return { key: string, action: string|fun(ctx: jig.Context, args: table?), args?: table }[]
function jig.bindings() end

---@class jig.Paths Paths used by Jig. Any path Jig cannot determine is nil.
---@field config? string Configuration directory containing init.lua.
---@field sessions? string Session files directory.
---@field program? string Path to the Jig binary.
---@field docs? string Installed documentation directory.
---@field data? string Data directory of Jig and its extensions, such as `~/.local/share/jig`.

---Paths used by Jig, useful in sandbox rules.
---@type jig.Paths
jig.paths = {}

---@class jig.ToolAnnotations Semantic hints about a tool's effects (for example, from MCP `annotations`). Unspecified fields are nil.
---@field title? string
---@field read_only? boolean
---@field destructive? boolean
---@field idempotent? boolean
---@field open_world? boolean

---@class jig.ToolInfo
---@field name string
---@field description string
---@field prompt string[]
---@field parameters table The JSON schema of the arguments.
---@field actions jig.ToolAction[]
---@field read_only boolean Whether the tool is marked read-only.
---@field annotations jig.ToolAnnotations Semantic hints about the tool's effects.

---@class jig.ToolAction
---@field name string Such as "background". Bound as the tool's name, a dot and this, such as "bash.background".
---@field label string Human-readable label, such as "run in background".

---Registered tools (built-in and custom) keyed by name, or nil if missing.
---Each access returns a fresh copy safe to mutate.
---@type table<string, jig.ToolInfo>
jig.tools = {}

jig.json = {}

---JSON `null` in arrays or at the top level.
---@type lightuserdata
jig.json.null = nil

---Encodes a Lua value as JSON. Empty tables encode as `{}` unless marked with `jig.json.array`.
---@param value any
---@return string
function jig.json.encode(value) end

---Parses a JSON string. `null` fields in objects are omitted. `null` in arrays or at the top level decodes to `jig.json.null`.
---@param text string
---@return any
function jig.json.decode(text) end

---Marks a table as an array, so that an empty one becomes `[]`. Without a table, makes a new one.
---@param table? table
---@return table
function jig.json.array(table) end

---Files and directories. Relative paths start at the working directory of the session. A function that fails returns `nil` and `"<path>: <reason>"`.
jig.fs = {}

---@class jig.FileInfo
---@field type "file"|"directory"|"symlink"|"other"
---@field size integer
---@field mtime number When the file changed last, in seconds since 1970.

---@class jig.DirEntry
---@field name string
---@field type "file"|"directory"|"symlink"|"other"

---The contents of a file, of at most 64 MiB.
---@param path string
---@return string?, string?
function jig.fs.read(path) end

---The lines of a file without their `\n`, for a `for` loop, which closes the file when it ends. A line longer than 64 MiB raises an error.
---@param path string
---@return (fun(): string?)?, string?
function jig.fs.lines(path) end

---Writes `text` to a file, creating it if missing. `mode` (such as `tonumber("644", 8)`) applies to new files. `exclusive` fails if the file already exists.
---@param path string
---@param text string
---@param options? { append?: boolean, exclusive?: boolean, mode?: integer }
---@return true?, string?
function jig.fs.write(path, text, options) end

---Stats a path, following symlinks. Returns nil without error if the path does not exist.
---@param path string
---@return jig.FileInfo?, string?
function jig.fs.stat(path) end

---Stats a path without following a trailing symlink. Returns nil without error if the path does not exist.
---@param path string
---@return jig.FileInfo?, string?
function jig.fs.lstat(path) end

---The entries of a directory, sorted by name.
---@param path string
---@return jig.DirEntry[]?, string?
function jig.fs.list(path) end

---The absolute path with no links.
---@param path string
---@return string?, string?
function jig.fs.realpath(path) end

---Creates a directory. With `parents`, creates missing parent directories and ignores existing directories.
---@param path string
---@param options? { parents?: boolean }
---@return true?, string?
function jig.fs.mkdir(path, options) end

---Removes a file or an empty directory. With `recursive`, a directory and all it holds.
---@param path string
---@param options? { recursive?: boolean }
---@return true?, string?
function jig.fs.remove(path, options) end

---@param from string
---@param to string
---@return true?, string?
function jig.fs.rename(from, to) end

---Creates a directory in the temporary directory, accessible only to the current user. Remove it when you are done.
---@param prefix? string The start of its name. Default: `jig-`.
---@return string?, string?
function jig.fs.tempdir(prefix) end

---Hashes and random values.
jig.crypto = {}

---A random version 4 UUID in lower case.
---@return string
function jig.crypto.randomuuid() end

---`count` random bytes, at most 1 MiB.
---@param count integer
---@return string
function jig.crypto.randombytes(count) end

---The SHA-256 hash of `text`, as 64 hex digits in lower case.
---@param text string
---@return string
function jig.crypto.sha256(text) end

---Commands.
jig.process = {}

---@class jig.RunResult
---@field code integer The exit code, or 128 plus the signal that ended the command.
---@field signal? integer The signal that ended the command.
---@field stdout string
---@field stderr string

---Runs a command and waits for it to exit. A string runs via `/bin/sh -c`; an
---array specifies the executable and arguments. Runs in its own process group,
---which is killed on timeout. Yields so other Lua code keeps running except in
---widget renderers and Lua coroutines. Fails if the command cannot start, times
---out, is interrupted, or exceeds 64 MiB on stdout or stderr.
---@param command string|string[]
---@param options? { cwd?: string, env?: table<string, string|false>, input?: string, timeout?: number }
---@return jig.RunResult?, string?
function jig.process.run(command, options) end

---Paths as text. These functions do not touch the file system.
jig.fs.path = {}

---Joins paths with `/`.
---@param ... string
---@return string
function jig.fs.path.join(...) end

---Resolves paths sequentially from the working directory, normalizing `.` and
---`..` without following symlinks.
---@param ... string
---@return string
function jig.fs.path.resolve(...) end

---The path from `from` to `to`.
---@param from string
---@param to string
---@return string
function jig.fs.path.relative(from, to) end

---The path without its last part, or nil for `/` or a single-component path.
---@param path string
---@return string?
function jig.fs.path.dirname(path) end

---The last part of the path.
---@param path string
---@return string
function jig.fs.path.basename(path) end

---The extension of the last part, with its dot, such as `.zig`, or `""`.
---@param path string
---@return string
function jig.fs.path.extname(path) end

---@param path string
---@return boolean
function jig.fs.path.isabsolute(path) end

---Replaces `~` or a leading `~/` with the home directory.
---@param path string
---@return string
function jig.fs.path.expand(path) end

---Whether `path` matches `pattern`, where `*` and `?` match inside one part and `**` matches across parts.
---@param pattern string
---@param path string
---@return boolean
function jig.fs.path.match(pattern, path) end

---The home directory, or nil when it is unknown.
---@return string?
function jig.fs.path.home() end

---The directory for temporary files: `TMPDIR` or `/tmp`.
---@return string
function jig.fs.path.temp() end
