---@meta
-- The `jig` table that init.lua uses. `zig build` installs this file as
-- share/jig/types/jig.lua below the prefix; add that directory to the
-- `workspace.library` of the Lua language server.

---@class jig
jig = {}

---@class jig.Context What every function that jig calls gets first, except `catalog.parse`.
---@field now number Unix time in seconds, with a fraction, when the function is called.
---@field cwd string The working directory of the session.
---@field session? string The id of the session. Nil while init.lua runs and without a session.

---@class jig.RenderContext: jig.Context
---@field tools table<string, jig.ToolMethods> The tools that this call may use, by name. One that it may not use, or that does not exist, is nil. The name of this tool gives the tool that it took the place of.

---@class jig.ToolContext: jig.RenderContext
---@field activity fun(text: string) Shows `text` in place of "Working" until the run ends. Does nothing in a subagent.

---@class jig.ToolMethods The functions of a tool in `ctx.tools`, for the call of the context.
---@field execute fun(args: table?): string?, string?, any? Runs the tool and returns what its `execute` returns: the text, the message of a failure, and the details through JSON. It does not raise an error if the tool fails. If this tool replaced the tool, the tool runs as part of this call, and the hooks do not run again. A different tool runs through the hooks, and the UI does not show its call. Raises an error in `render_call` and `render_result`.
---@field render_call fun(args: table): jig.Span[], jig.Span[]? Returns the row text and the open text of a call with `args`, as the `render_call` of the tool gives them. The open text is nil if the tool gives none. If the tool has no `render_call`, the row text is the raw arguments.
---@field render_result fun(result: { text: string, details: any? }): jig.Span[]?, jig.Span[]? Returns the summary and the open text of `result`, as the `render_result` of the tool gives them. Each value is nil if the tool gives none. If the tool has no `render_result`, the summary is nil and the open text is the result text.

---@class jig.Tool
---@field name string A tool with the name of an earlier one takes its place.
---@field description? string What the model reads about the tool.
---@field prompt? string[] Guidelines for the model, each a line of Markdown that the system prompt shows as a bullet while the tool is registered.
---@field parameters? table The JSON schema of the arguments.
---@field actions? jig.ToolAction[] What the user can do to a running call, as keys and hints. The tool's own name runs the actions of the tool it took the place of, in the same order, so a replacement that runs it through `ctx.tools` passes its actions on.
---@field execute fun(ctx: jig.ToolContext, args: table): string?, string?, any? Returns the text for the model, the message of a failure, which the model reads in place of the text, and details that the model does not see: any value that `jig.json.encode` takes. An error is a failed result with a traceback.
---@field render_call? fun(ctx: jig.RenderContext, args: table): jig.Segment?, jig.Segment? Sets how a UI shows a call. Return the row text and the open text. The row text shows after the tool name. The open text shows above the result when the user opens the call. If the row text is nil, the UI hides the call, its result and the calls of the subagent that the call starts. If the open text is nil, the open call shows no more text. The TUI then shows a long row text in full. If a tool has no `render_call`, the UI shows the raw arguments. If the tool replaced a different tool, the UI uses the `render_call` of that tool.
---@field render_result? fun(ctx: jig.RenderContext, result: { text: string, details: any? }): jig.Segment?, jig.Segment? Sets how a UI shows a result. Return the summary and the open text. The summary shows after the row text of the call. A summary that is a string is muted. The open text shows below the row text when the user opens the call. If a value is nil, the UI does not show it. `result.details` contains the details from `execute` through JSON, or nil. If a tool has no `render_result`, the open call shows the result text. If the tool replaced a different tool, the UI uses the `render_result` of that tool.

---Adds a tool that the model can call. Only available during init.
---@param tool jig.Tool
function jig.tool(tool) end

---@class jig.ToolCall
---@field id string
---@field name string
---@field args_json string

---@class jig.ProviderState Data that an API gave with a reply, such as signed reasoning.
---@field shape jig.Shape The API that reads it.
---@field model string The full name of the model that gave it. Another model does not read it.
---@field json string

---@class jig.Message
---@field role "user"|"assistant"|"tool_result"|"event"|"summary" A summary stands for the part of the conversation before it, which was compacted.
---@field text string
---@field thinking? string Only for an assistant.
---@field tool_calls? jig.ToolCall[] Only for an assistant.
---@field state? jig.ProviderState Only for an assistant. Keep it as it is: the API needs it back.
---@field call_id? string Only for a tool result.
---@field source? string Only for an event: what raised it.

---@class jig.Prompt
---@field system string
---@field messages jig.Message[]

---@class jig.Call
---@field name string
---@field args? table

---@class jig.Result
---@field call jig.Call
---@field text string
---@field is_error boolean

---@class jig.ui.Ui A UI that attaches.
---@field name string Which UI it is, such as "tui".
---@field options table The options of the UI, which each UI has its own of. The TUI has `jig.ui.TuiOptions`.

---Adds a hook during init. Hooks run in the order they were added.
---
---`before_request` can return a table with a new `system` or new `messages` for one request. The conversation does not change.
---`tool_call` can return a reason, and then the call does not run; or the
---handle of a dialog, and then the call waits for it and what its function
---returns is the answer. A dialog that is cancelled, or whose function
---fails, blocks the call.
---`tool_result` can return a new text, or a table with `text` and `is_error`.
---A `tool_call` hook that fails blocks the call, and a `tool_result` hook
---that fails withholds the result. Their notice leaves out the message.
---After an interrupt, jig soon stops the Lua code of a `tool_result` hook,
---and the result is withheld. Other hooks that fail change nothing.
---`run_end` runs when a prompt ended.
---`ui_attach` runs when a UI attaches, and can change `ui.options`.
---@overload fun(event: "before_request", hook: fun(ctx: jig.Context, prompt: jig.Prompt): { system?: string, messages?: jig.Message[] }?)
---@overload fun(event: "tool_call", hook: fun(ctx: jig.Context, call: jig.Call): (string|jig.Overlay)?)
---@overload fun(event: "tool_result", hook: fun(ctx: jig.Context, result: jig.Result): (string|{ text?: string, is_error?: boolean })?)
---@overload fun(event: "run_end", hook: fun(ctx: jig.Context))
---@overload fun(event: "ui_attach", hook: fun(ctx: jig.Context, ui: jig.ui.Ui))
---@param event "before_request"|"tool_call"|"tool_result"|"run_end"|"ui_attach"
---@param hook function
function jig.on(event, hook) end

---Shows one line to the user.
---@param text string
---@param level? "info"|"error" The default is "info".
function jig.notify(text, level) end

---@class jig.Levels What the provider calls each reasoning level. A level that is left out is not supported. For "anthropic_messages", a level other than `off` is the effort of adaptive thinking, and the value of `off` is not sent.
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
---@field store? boolean Lets the server keep the reply. The default is false: the reasoning goes back encrypted in each request.

---@class jig.Model
---@field id? string The name the provider knows the model by. The default is the name of the model.
---@field url? string Where the model is asked, resolved against the url of its provider as a link is: `"/v1/messages"` keeps only its scheme, host and port, and `"v1/messages"` replaces what follows its last "/". Expanded as that url is. The query of the provider's url does not carry over. The default is the url of the provider.
---@field shape? jig.Shape The default is the shape of the provider.
---@field chat_completions? jig.ChatCompletionsOptions Wins over the options of the provider, field by field.
---@field responses? jig.ResponsesOptions Wins over the options of the provider, field by field.
---@field levels? jig.Levels
---@field context_window? integer In tokens.
---@field max_output? integer The most tokens one reply may hold.
---@field compaction? { reserve?: integer, keep_recent?: integer } Wins over `jig.compaction` for this model, field by field.
---@field cost? jig.Cost
---@field images? boolean Whether the model sees images, such as a screenshot that `read` gives. The default is true. A model with `images = false` reads a note in their place.

---@alias jig.Shape
---| "chat_completions" # The OpenAI chat completions API.
---| "anthropic_messages" # The Anthropic Messages API. The credential goes in an `x-api-key` header by default.
---| "openai_responses" # The OpenAI Responses API.

---@class jig.Provider
---@field shape? jig.Shape The shape of a model without one of its own. The default is "chat_completions".
---@field url string `${NAME}` stands for the environment variable NAME, and `${NAME:-text}` for `text` when NAME is not set or empty.
---@field session_header? string The header that carries the id of the session.
---@field headers? table<string, string> A value is expanded as `url` is.
---@field credential_header? jig.CredentialHeader Where the credential goes. The default is an `Authorization: Bearer` header, or the header of the shape. A header in `headers` with the same name wins.
---@field chat_completions? jig.ChatCompletionsOptions
---@field responses? jig.ResponsesOptions
---@field models? table<string, jig.Model> The models by name. One here takes the place of a model of the catalog with the same name.
---@field catalog? jig.Catalog Where more models come from.

---@class jig.CredentialHeader
---@field name string
---@field scheme? string Comes before the credential, with a space, as "Bearer" does. Without it, the header holds the credential alone.

---@class jig.Catalog A list of models on a server. jig keeps a copy, uses it at the start, and asks the server for a new one in the background.
---@field url string Resolved against the url of the provider as the url of a model is, and expanded as it is. A url with the origin of the provider gets its headers and its credential.
---@field headers? table<string, string> Sent with the request, expanded as the headers of the provider.
---@field parse? fun(doc: any): table<string, jig.Model> Makes the models of the decoded body. The default reads `{ data = { { id = ... } } }`, the form of OpenAI `GET /models`.

---@class jig.SandboxPaths
---@field allow? string[] Path patterns to open.
---@field deny? string[] Path patterns to close.

---@class jig.Sandbox
---A pattern is a path: absolute, from `~`, or from the working directory.
---`*` and `?` match inside one part of the path and `**` matches across
---parts. A pattern also covers everything below what it matches. The rule
---with the longer text before its first wildcard wins, and of two equal
---rules the deny wins. With no rule, a read is allowed and a write is not.
---@field read? jig.SandboxPaths
---@field write? jig.SandboxPaths
---@field network? "open"|"none"
---@field env? { allow?: string[] } With the sandbox on, the names of the only variables that commands get, with `*`, besides PATH, HOME, TMPDIR and the locale (LANG and the POSIX LC_ variables), which they always get.
---@field commands? table<string, jig.SandboxDecision|fun(ctx: jig.Context, run: { args: string[], cwd: string }): jig.SandboxDecision?> Rules of single commands, by name. A function decides each time the command starts, from its arguments and directory, and nil means the base.

---@alias jig.SandboxDecision
---| jig.Sandbox # Rules that join the base. Of two equally long rules, the command's wins.
---| "deny" # The command does not run.
---| { [1]: "deny", [2]: { reason?: string } } # The command does not run, and the model gets the reason.
---| "ask" # The command runs with the base when the user allows it.
---| { [1]: "ask", [2]: jig.Sandbox } # The command runs with these rules when the user allows it.

-- Settings that are data. jig sets them to the defaults before init.lua
-- runs and reads them after, so plain Lua changes them.

---Names of context files, read in the config directory and in every
---directory from the root down to the working directory.
---@type string[]
jig.context = { "AGENTS.md" }

---Places of skills, highest priority first. "~/" starts at the home
---directory, and a relative path at the working directory. Starts as the
---project's .agents/skills, ~/.local/share/jig/skills, ~/.config/jig/skills
---and ~/.agents/skills.
---@type string[]
jig.skills = {}

---Places of agents, highest priority first, as for `jig.skills`. Each
---Markdown file in them is an agent that the agent tool can start. Starts
---as the project's .agents/agents, ~/.local/share/jig/agents,
---~/.config/jig/agents and ~/.agents/agents.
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

---@class jig.McpServer A Model Context Protocol server that jig reaches over HTTP. Its tools are named `<server>__<tool>`.
---@field url string Expanded as the url of a provider.
---@field headers? table<string, string> Sent with every request. A value is expanded as `url` is.
---@field tools? string[] The names of the tools to keep, as the server names them. The default keeps all.

---MCP servers by name. jig connects to each in the background when it
---starts; the first prompt waits up to 30 seconds for those that still connect.
---@type table<string, jig.McpServer>
jig.mcp = {}

---The sandbox, or nil for none, the default. With a table and no rule, a
---read is allowed and a write is not, except to /dev/null. A write deny also
---stops a rename of each directory above it. A table that jig cannot read
---gives a sandbox with no rules.
---@type jig.Sandbox?
jig.sandbox = nil

---The providers by name, the built-in ones to start. The token of a
---provider is not part of it.
---@type table<string, jig.Provider>
jig.providers = {}

---@class jig.Auth Where the credential of a provider comes from. It holds no
---secret. `jig auth login` saves a key in the credential file. The command
---takes precedence, then the credential file, then the variable.
---@field command? string A command whose output is the credential, such as `pass show cloud`. It runs once per core, outside the sandbox.
---@field env? string The variable that holds the credential.

---Where the credentials of providers come from, by provider name. A provider
---with neither an entry here nor a key in the credential file sends no
---credential. A provider whose credential is missing is left out.
---@type table<string, jig.Auth>
jig.auth = { ["workers-ai"] = { env = "CLOUDFLARE_API_TOKEN" }, ["cloudflare-ai-gateway"] = { env = "CLOUDFLARE_API_TOKEN" } }

---The model: "provider/name", or the name alone when one provider has a
---model with that name. In init.lua, what a new session starts with; when
---it is empty or cannot be used, the session starts with the first model
---that can be used, by provider and name. Once the core runs, the model of
---the next request, empty when none can be used: writing it selects a model
---as the UI does, and an unknown model is an error.
---@type string
jig.model = ""

---The reasoning level, like `jig.model`. A model that lacks the level uses
---the nearest one it has, and reading gives that one. Once the core runs,
---writing it is an error when no model can be used.
---@type "off"|"low"|"medium"|"high"|"max"
jig.thinking = "medium"

---Sections of the system prompt in Markdown, in order, after the guidelines
---of the tools. Starts with one that tells the model where the docs of jig
---are, when they are installed.
---@type string[]
jig.prompt = {}

---@class jig.Attrs How a span looks. A UI gives each role its colors.
---@field role? "normal"|"muted"|"accent"|"added"|"removed"|"warning"|"error"|"hint"
---@field bold? boolean
---@field italic? boolean
---@field spinner? number A spinner in place of the text, with a new frame every `spinner` seconds. Each line of the text is a frame. `jig.ui.spinner()` makes one.
---@field gutter? boolean Text at the start of a line that is not part of it, such as a line number. The rows of the line that wrap start after it, and a selection leaves it out.

---@alias jig.Span string|{ [1]: string, [2]: jig.Attrs? } A piece of text: plain, or `{ "text", { bold = true } }`.

---@alias jig.Segment string|jig.Span[] One piece of a row: a text, or a list of spans.

---@class jig.Usage What the session used.
---@field input integer Prompt tokens that no cache gave.
---@field output integer Tokens of the replies, with the reasoning.
---@field cache_read integer Prompt tokens that a cache gave.
---@field cache_write integer Prompt tokens that went into a cache.
---@field cost number In USD, at the prices that the models have now. It leaves out the models without a price.
---@field unpriced integer How many of the models have no price.
---@field models table<string, jig.ModelUsage> What each model used, by `provider/name`, also those of subagents.
---@field cache_hit? number The part of the prompt tokens that a cache gave, from 0 to 1. Nil without prompt tokens.
---@field context? { tokens: integer, window: integer } How many tokens the conversation holds and how many the model can hold. Nil while one of them is unknown.

---@class jig.ModelUsage What one model used in the session.
---@field input integer
---@field output integer
---@field cache_read integer
---@field cache_write integer
---@field cost? number In USD. Nil when the model has no price.

---What the session used so far.
---@return jig.Usage
function jig.usage() end

---@class jig.UiContext: jig.Context What the functions of `jig.ui` can show of the session.
---@field model string "provider/name". Empty when no model can be used.
---@field thinking? "off"|"low"|"medium"|"high"|"max" The reasoning level. Nil for a model without reasoning.
---@field home? string The home directory of the user. Nil when it is unknown.
---@field activity? { text: string, progress?: integer } What the core does, such as "Working" during a run, with the progress in percent when it is known. Nil when it is idle. A short activity does not show at all, and a shown one stays a moment.
---@field usage jig.Usage What `jig.usage` gives.
---@field actions jig.Action[] The actions that can run now, as `jig.actions` has them, in the order to show them: those of the running call, `recall`, then `interrupt`.

---@class jig.Borders
---@field top? jig.Segment[]
---@field bottom? jig.Segment[]

-- The functions of `jig.ui` that make widgets return segments, which the UI
-- lays out: a terminal spreads the segments of a row evenly over it, so two
-- segments sit at the left and the right edge, and an empty segment keeps
-- its place. jig calls them whenever a field of `ctx` other than `now`
-- changes, so they must depend on nothing else and change nothing. One that
-- shows the time returns a second value, `{ expires = time }`, with a time
-- such as `ctx.now`, and jig calls it again then, after 0.1 s at the
-- soonest. Each one starts as the one of
-- jig, which returns every segment as a list of spans. Assign a function to
-- replace one, and call the old one to add to it.
jig.ui = {}

---The rows of the footer, each a list of segments. The footer of jig has the
---working directory, then the usage with the model at the right.
---@param ctx jig.UiContext
---@return jig.Segment[][]
---@return jig.Expiry?
function jig.ui.footer(ctx) end

---The borders of the editor, each a list of segments. A terminal fills a
---border with "─" and keeps one cell of it at each end; the text of a
---segment brings its own spaces. The editor of jig has
---`" " .. jig.ui.spinner() .. " " .. text .. " "` at the left of the top
---border while there is an activity, with ` (N%)` after the text when its
---progress is known, and the keys of the actions at the right.
---@param ctx jig.UiContext
---@return jig.Borders
---@return jig.Expiry?
function jig.ui.editor(ctx) end

---@class jig.Expiry
---@field expires? number When to call the function again, in Unix time in seconds.

---@class jig.Item An item of a list: a string, or a table.
---@field label string
---@field detail? string Shown after the label, muted.
---@field value? any What the list submits. The default is the label.

---@class jig.Widget A widget. Any other child of a widget, a string, a span or a segment, is text that wraps.
---@field kind "list"|"field"|"column"|"row"|"box"

---@class jig.Event What the user did in an overlay.
---@field kind "submit"|"cancel" A cancel (esc) closes the overlay.
---@field overlay jig.Overlay
---@field widget? jig.Widget The widget that submitted.
---@field value? any The value of the item that a list submitted, or the text of a field.

---@class jig.Overlay The handle of an open overlay.
---@field id integer
---@field update fun(self: jig.Overlay, tree: jig.Widget|jig.Segment) Gives it new widgets. A widget of the same kind at the same place keeps what the user did in it.
---@field close fun(self: jig.Overlay) Closes it.

---@class jig.OverlayOptions
---@field place? "center"|"top"|"bottom" The default is "center".
---@field width? integer|string Cells, or a part of the screen such as "60%", the default.
---@field height? integer|string Cells or a part of the screen. The default fits the widgets.
---@field on? fun(ctx: jig.Context, event: jig.Event): string? Hears each event. What it returns when the overlay closes is the answer to a hook that waits for it.

---Opens an overlay above the others, with the focus. Typing and moving in its
---widgets happen in the UI; `on` hears when the user submits or cancels.
---Without a UI the overlay is cancelled at once. A `tool_call` hook can
---return the handle, and the call waits for the answer.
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

---A dialog that picks one of `items`, which typing filters. `fn` gets the
---value of the item, or nil when the user cancelled.
---@param items (string|jig.Item)[]
---@param opts? { title?: string, selected?: integer }
---@param fn fun(ctx: jig.Context, value: any): string?
---@return jig.Overlay
function jig.ui.select(items, opts, fn) end

---A dialog that asks yes or no, with no selected. `fn` gets true for yes,
---and false for no or a cancel.
---@param text jig.Segment
---@param fn fun(ctx: jig.Context, yes: boolean): string?
---@return jig.Overlay
function jig.ui.confirm(text, fn) end

---A dialog that asks for a line of text. `fn` gets the text, or nil when
---the user cancelled.
---@param prompt string
---@param opts? { value?: string, placeholder?: string }
---@param fn fun(ctx: jig.Context, text: string?): string?
---@return jig.Overlay
function jig.ui.ask(prompt, opts, fn) end

---A span that the UI animates: `frames` in turn, each for `interval`
---seconds, 0.05 at the least. Without them, jig's own spinner. `..` joins it
---with text or spans into a segment, and a segment that `..` made joins on.
---@param opts? { frames?: string[], interval?: number }
---@return jig.Span
function jig.ui.spinner(opts) end

---@class jig.Action An action that can run now.
---@field name string Such as "interrupt", or "bash.background" for an action of a tool.
---@field label string What a person reads, in lower case.
---@field key? string The newest key bound to it, such as "esc". Nil when none is.
---@field trigger? fun(): boolean Runs it. Returns false when it cannot run any more. Only in `jig.actions`.

---The actions of the core that can run now, at their names: `interrupt`
---while a run goes on, `recall` while prompts are queued, and the actions of the running call under the name of
---its tool, such as `jig.actions.bash.background`. Read only.
---@type table<string, jig.Action|table<string, jig.Action>>
jig.actions = {}

---Binds a key: modifiers and one key joined by "+", such as
---"ctrl+shift+r", "alt+b" or "esc", in any case and order. A key can have
---many bindings: the newest one whose action can run now handles it, and a
---key that none handles goes to the editor.
---
---The action is the name of an action of the UI ("submit", "newline",
---"clear_prompt", "quit", "page_up", "page_down", "toggle_expanded",
---"toggle_thinking", "cycle_model", "cycle_level", "pick_model", "restart"), of the core
---("interrupt", "recall", and "compact", which takes `{ instructions = "..." }`), or of a
---tool ("bash.stop", "bash.background"); or a function, which gets `args`
---and always handles its key.
---@param key string
---@param action string|fun(ctx: jig.Context, args: table?)
---@param args? table
function jig.bind(key, action, args) end

---Removes the bindings of a key, or only those to the action `action`.
---@param key string
---@param action? string
function jig.unbind(key, action) end

---Every binding, the defaults of jig first, the newest last.
---@return { key: string, action: string|fun(ctx: jig.Context, args: table?), args?: table }[]
function jig.bindings() end

---@class jig.Paths Where jig keeps things. A place that jig cannot find is nil.
---@field config? string The config directory, with init.lua.
---@field sessions? string The directory of the session files.
---@field program? string The jig program.
---@field docs? string The docs of jig.

---The places of jig, for sandbox rules that keep the agent out of them.
---@type jig.Paths
jig.paths = {}

---@class jig.ToolInfo
---@field name string
---@field description string
---@field prompt string[]
---@field parameters table The JSON schema of the arguments.
---@field actions jig.ToolAction[]

---@class jig.ToolAction
---@field name string Such as "background". Bound as the tool's name, a dot and this, such as "bash.background".
---@field label string What a person reads, such as "run in background".

---The tools that are registered now, built-in or not, by name, or nil. Each access gives a fresh table, which you can change.
---@type table<string, jig.ToolInfo>
jig.tools = {}

jig.json = {}

---JSON null in an array.
---@type lightuserdata
jig.json.null = nil

---The JSON text of a value. An empty table is `{}`, unless `jig.json.array` marked it.
---@param value any
---@return string
function jig.json.encode(value) end

---The value of a JSON text. A null in an object is a missing field, and a null in an array is `jig.json.null`.
---@param text string
---@return any
function jig.json.decode(text) end

---Marks a table as an array, so that an empty one becomes `[]`. Without a table, makes a new one.
---@param table? table
---@return table
function jig.json.array(table) end
