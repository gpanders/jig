---@meta
-- The `jig` table used by init.lua. `zig build` installs this file as
-- share/jig/types/jig.lua below the prefix. Add that directory to
-- `workspace.library` for the Lua language server.

---@class jig
jig = {}

---@class jig.CompactOptions Options passed to `ctx.compact`.
---@field instructions? string Extra instructions appended to the compaction prompt.

---@class jig.SpawnOptions Options passed to `ctx.spawn`.
---@field title string Non-empty title for the new child agent.
---@field prompt string Non-empty initial message sent from this context's agent.
---@field agent? string Optional agent definition name (defaults to `"default"`).
---@field cwd? string Optional working directory for the child agent, absolute or relative to the caller's working directory.
---@field vars? table<string, any> Agent variables that the child agent has before its first turn, by name. Values must be JSON-encodable. The agent's journal saves them.
---@field model? string Model as `provider/name`. Omit to use the model of the agent definition, or of this context's agent.
---@field thinking? "off"|"low"|"medium"|"high"|"max" Thinking level. Omit to use the level of the agent definition, or of this context's agent.
---@field ephemeral? boolean Whether the child agent leaves the session once its work ends. It stays until this callback ends, and while a UI shows it. Neither it nor the agents below it have a journal, so they do not resume with the session. Defaults to `false`.
---@field hidden? boolean Whether UIs list the child agent, and the agents below it, only on demand. Defaults to `false`.
---@field limits? jig.WorkLimits Limits on the child agent's work. A field here replaces that field of the agent definition's `limits`.

---@class jig.WorkLimits Limits on one period of an agent's work, from when it becomes busy until it is quiescent. When it reaches a limit, the agent stops as if by `ctx.stop`. Agents below it do not inherit the limits.
---@field steps? integer Maximum number of steps. A step is one model request with its reply and tool calls. Retried requests and compaction do not count.
---@field time? number Maximum duration in seconds.
---@field cost? number Maximum cost in USD, including the agents below it. Models without a price do not count.

---@class jig.WorkResult How an agent's work ended.
---@field reason "completed"|"failed"|"stopped"|"limit"
---@field limit? "steps"|"time"|"cost" The limit that ended the work. Set when `reason` is `"limit"`.
---@field text string The agent's last reply, or an empty string. It can be incomplete when `reason` is not `"completed"`.
---@field error? string Why the work did not complete.

---@class jig.Spawned Result returned by `ctx.spawn`.
---@field agent string Agent ID of the spawned child agent.

---@class jig.InterruptOptions Options passed to `ctx.interrupt`.
---@field agent? string Target agent ID or `/N` shorthand (`/0` for root; defaults to this context's agent).
---@field reason? string Stops the active turn with this warning notice and history marker instead of `"interrupted"`.

---@class jig.StopOptions Options passed to `ctx.stop`.
---@field agent? string Target agent ID or `/N` shorthand (`/0` for root; defaults to this context's agent).

---@class jig.PostOptions Options passed to `ctx.post`.
---@field name? string Namespaced entry name (`namespace.name`, lowercase letters, digits, and underscores; `jig` is reserved). The model receives the name with the entry's text.
---@field text? string Non-empty presentation text. An entry without text is invisible to the model and the user.
---@field data? any Structured JSON data kept in the entry. It is never serialized into model context or shown to the user.
---@field to? string|string[] Recipients: agent IDs or `/N` shorthand (`/0` for root). Defaults to this context's agent, or the root agent when the context has no agent.
---@field visibility? "both"|"user"|"agent" Who receives `text`. Defaults to `"both"`. Requires `text`. Data is always retained in history.
---@field delivery? "interrupt"|"queue"|"defer" How the model receives `text`. `"queue"` (default) delivers it before the recipient's next request and starts an idle recipient. `"defer"` waits for the recipient's next turn. `"interrupt"` ends the recipient's current step. Only an entry whose text the model receives may set it. An agent may interrupt only itself or agents below it.

---@class jig.UsageOptions Options passed to `jig.usage`.
---@field agent? string Agent ID or `/N` shorthand (`/0` for root). Defaults to the calling agent in `lua` tool scripts, or the root agent in extensions.
---@field include_children? boolean Whether to include descendant agents in token and cost totals. Defaults to `true`.

---@class jig.JobsListOptions Options passed to `jig.jobs.list`.
---@field agent? string Agent ID or `/N` shorthand (`/0` for root). Defaults to the calling agent in `lua` tool scripts, or the root agent in extensions.
---@field include_children? boolean Whether to include jobs started by descendant agents. Defaults to `false`.

---@class jig.Context First argument to callbacks invoked by Jig (except `catalog.parse`).
---@field now number Unix time in seconds (with fraction).
---@field cwd string The agent's working directory, or Jig's startup directory when the context has no agent.
---@field session? string The agent's session ID, or nil without an agent or with `--no-session`.
---@field agent? jig.AgentView The callback's agent, or nil in callbacks without an agent. Changes to the table have no effect.
---@field set (fun(key: "title", value: string?)) | (fun(key: "activity", value: string?)) | (fun(key: "model", value: string)) | (fun(key: "thinking", value: "off"|"low"|"medium"|"high"|"max")) Updates `"title"`, `"activity"`, `"model"`, or `"thinking"` for this context's agent. Raises an error when the context has no agent. `ctx.agent.title` returns the new title at once. `ctx.agent.model` and `ctx.agent.thinking` do not change in the current callback.
---@field post fun(options: jig.PostOptions): boolean?, string? Posts a session entry to one or more agents. Raises on invalid options; returns `true` on delivery or `nil` and an error string when delivery is refused.
---@field compact fun(options?: jig.CompactOptions): boolean Queues a compaction of this agent's tree. Returns false if compaction cannot run (busy, no usable model, or outside an agent).
---@field spawn fun(options: jig.SpawnOptions): jig.Spawned?, string? Spawns a child agent under this context's agent with its initial prompt and returns `{ agent }`, or nil and an error string. It opens no job. Use `ctx.wait` to wait for the agent.
---@field wait fun(agent: string): jig.WorkResult?, string? Waits until `agent` (agent ID or `/N` shorthand) becomes quiescent and returns how its work ended, or nil and an error string when it cannot wait. Raises an error outside a yieldable callback.
---@field interrupt fun(options?: jig.InterruptOptions): string?, string? Ends the current turn of `options.agent` (defaulting to this context's agent) and returns the result text (including any returned queued prompts), or nil and an error string.
---@field stop fun(options?: jig.StopOptions): string?, string? Stops `options.agent` (defaulting to this context's agent), every busy agent below it, and their jobs, returning the result text (including any returned queued prompts), or nil and an error string.
---@field after? fun(seconds: number, fn: fun(ctx: jig.Context)): jig.Timer Schedules `fn(ctx)` once after `seconds` with a context for this agent. Present only when `ctx.agent` is set.
---@field async jig.Async Runs functions concurrently and starts tasks that continue after the callback returns.
---@field actions? table<string, jig.Action|table<string, jig.Action>> Read-only core and extension actions available to this agent: `interrupt` while a turn is active, `stop` while the agent or an agent below it runs or has running jobs, `recall` while the user's prompts are queued, `send_now` while prompts are queued during an active turn, `compact` while idle with a usable model, `mcp_refresh` and `mcp_connect` while MCP servers are configured, `set_transcription_model` while another transcription model can be selected, `convert` (only UIs can run it) while a converter for a code block language is registered, and actions registered with `jig.action`. Nil when the context has no agent.
---@field calls? jig.RunningCall[] Read-only list of this agent's running calls, in the order they started. Nil when the context has no agent.
---@field emit fun(namespace: string, name: string, event?: table): table Emits an extension event (`namespace .. "." .. name`) with this context and returns `event`.

---@alias jig.JobStatus "running"|"completed"|"failed"|"stopped"

---@class jig.JobInfo Snapshot of a background job.
---@field id integer Job number, unique across the core.
---@field agent? string Canonical agent ID of the job's owner.
---@field tool string Tool name that started the job.
---@field label string Short label for the job (the command for `bash`, or the tool name).
---@field progress string Live one-line progress text while running, or `""` when unset or ended.
---@field status jig.JobStatus Current or terminal state of the job.
---@field elapsed number Elapsed time in seconds.
---@field active_ago? number Seconds since the last output or progress update while running, or nil before any activity and once ended.
---@field output? string Buffered output or result text (present on `jig.jobs.get(id)`).

---Background jobs in the active session.
jig.jobs = {}

---Returns background jobs for `opts.agent` (and optionally its descendants), or nil and an error string for an unknown agent or when no session is active.
---@param opts? jig.JobsListOptions
---@return jig.JobInfo[]?, string?
function jig.jobs.list(opts) end

---Returns one background job by its core-wide unique `id`, including its buffered `output`, or nil if unknown. Returns nil and an error string when no session is active.
---@param id integer
---@return jig.JobInfo?, string?
function jig.jobs.get(id) end

---Reads conversation history entries as plain tables and returns `(entries, count)`, or nil and an error string for an unknown agent or when no session is active.
---@param opts? jig.HistoryOptions
---@return jig.HistoryEntry[]?, string|integer?
function jig.history(opts) end

---@alias jig.HistoryKind "user"|"assistant"|"tool_call"|"tool_result"|"summary"|"post"

---@class jig.HistoryOptions
---@field agent? string Agent ID or `/N` shorthand. Defaults to the root agent in extensions and the calling agent in `lua` tool scripts.
---@field include_children? boolean Include descendant agents, sorted by timestamp, agent number, and branch order. Default false. Cannot be combined with `at`, `context = true`, or entry id bounds.
---@field kind? jig.HistoryKind|jig.HistoryKind[] Keep only entries with this kind or one of these kinds.
---@field tool? string Keep only assistant entries that call this tool, nested `tool_call` entries for it, and its tool results.
---@field name? string Keep only posted entries with this name.
---@field text? string Keep only entries whose searchable fields contain this phrase (ASCII case-insensitive).
---@field since? number Keep only entries with `time >= since` (Unix seconds, inclusive).
---@field until? number Keep only entries with `time < until` (Unix seconds, exclusive).
---@field limit? integer|false Maximum entries returned after `[from, to]` slicing (first `limit` if `from` is set, else last `limit`). `false` disables the limit. Defaults to 100 when `include_children` is true and unlimited otherwise.
---@field from? integer|string Start position (1-based, negative from the end, counted over kept entries) or entry id.
---@field to? integer|string End position (1-based, negative from the end, counted over kept entries) or entry id.
---@field at? string Entry id that ends the branch. Defaults to the agent's current position.
---@field context? boolean True returns the compacted context sent to the model. Default false returns the stored branch including entries before compaction.

---@class jig.HistoryCall
---@field id string
---@field name string
---@field args? any Decoded JSON arguments, or nil if invalid JSON.

---@class jig.HistoryImage
---@field media_type string
---@field bytes integer Decoded image byte size. Raw image data is omitted.

---@class jig.HistoryAttachment
---@field kind "paste"|"image"|"reference"
---@field content? string Captured text content for `paste` and text `reference` entries.
---@field media_type? string MIME type for `image` and image-valued `reference` entries.
---@field provider? string Registered provider name for `reference` entries.
---@field value? string Canonical reference value for `reference` entries.
---@field display? string Display identifier for `reference` entries.
---@field mime? string Optional MIME type for `reference` entries.
---@field path_only? boolean True when file contents were omitted.

---@class jig.HistoryEntry
---@field id string Stable entry id from the session journal.
---@field kind jig.HistoryKind
---@field agent string Canonical agent ID that owns the entry.
---@field time number Entry timestamp in fractional Unix seconds.
---@field text? string Presentation text, when the entry has one.
---@field attachments? jig.HistoryAttachment[] Present on `user` entries with captured attachments.
---@field thinking? string Present on `assistant` entries when non-empty.
---@field calls? jig.HistoryCall[] Present on `assistant` entries.
---@field origin? "agent"|"extension"|"client"|"jig" Present on posted entries: the kind of sender.
---@field from_agent? string Present on posted entries from an agent: the sender's agent ID.
---@field call_id? string Present on `tool_call` and `tool_result` entries.
---@field parent_call_id? string Present on nested `tool_call` and `tool_result` entries.
---@field args? any Decoded JSON arguments on `tool_call` entries, or nil if invalid JSON.
---@field is_error? boolean Present on `tool_result` entries.
---@field details? any Decoded JSON details on `tool_result` entries when present.
---@field images? jig.HistoryImage[] Present on `tool_result` entries that carry images.
---@field name? string Present on `tool_call` and posted entries with a name.
---@field data? any Present on posted entries with data in extensions (omitted in `lua` tool scripts).
---@field visibility? "user"|"agent" Present on posted entries whose text is not visible to both audiences.

---@class jig.AgentView
---@field id string The agent's id: the session's id for the root, `<session id>/<number>` for a child agent.
---@field parent? string The id of the agent that started it, or nil for the root.
---@field name string The agent's name.
---@field description string When to use the agent.
---@field title string The agent's current title, or `""` when unset. Each read returns the title at that time.
---@field tools? string[] The tools that it may use, or nil for the session tools less those in `without`.
---@field without string[] The session tools that it may not use when `tools` is nil.
---@field model? string The agent's active model as `provider/name`, or nil when no model is usable.
---@field thinking? "off"|"low"|"medium"|"high"|"max" Active thinking level for `model`, or nil if the model does not support thinking.
---@field limits jig.WorkLimits The limits on its work. Empty when it has none.

---@class jig.RenderContext: jig.Context
---@field tools table<string, jig.ToolMethods|table<string, jig.ToolMethods>> Tools callable in this scope, by name. Unavailable tools are nil. The tool's own name refers to the tool it replaced.

---@class jig.CallRenderContext: jig.RenderContext
---@field partial boolean True while the model is still streaming arguments and `args` holds only decoded top-level partial fields.

---@class jig.ToolContext: jig.RenderContext
---@field background boolean Whether this tool call is running as a background job.
---@field progress fun(text: string?) Reports live one-line progress for this running tool call. Passing `nil` or `""` clears it. Raises an error if called after advance returns.
---@field output fun(value: any) Adds `value` to the call's output, which the model reads and UIs show while the call runs. A string is added unchanged, without a newline. Any other JSON-encodable value is added as JSON. Yields when a caller watches output via a callback. Raises an error if called after advance returns.

---@class jig.PartAction Declarative action button attached to a part, referencing a registered action by name.
---@field name string Registered action name to invoke via `action_run`.
---@field label? string Optional button label. Defaults to `name` when omitted.
---@field icon? string Optional UI icon name.
---@field args? table Optional JSON-encodable arguments passed to the action.

---@class jig.PartInput Declarative text input payload for `bundle["application/vnd.jig.input+json"]`.
---@field action string Registered action name to invoke via `action_run` (at most 128 bytes).
---@field placeholder? string Optional placeholder shown when empty (at most 256 bytes).
---@field label? string Optional submit button label. Defaults to `"Submit"` (at most 64 bytes).
---@field icon? string Optional submit button icon name (at most 64 bytes).
---@field value? string Optional initial text value (at most 4096 bytes).
---@field field? string Optional key merged with the submitted text. Defaults to `"text"` (at most 64 bytes).
---@field args? table Optional JSON object of base arguments merged before `[field]` (at most 64 KB).

---@class jig.Part One part of a body. It needs a `title`, a `bundle`, `actions`, or `layout = "tabs"` with `parts`.
---@field title? jig.Segment Heading shown above this part.
---@field fold? "collapsed"|"expanded" Lets the user open and close the part under its title, and sets how the part first shows. Requires `title`. Not allowed on direct children of a `layout = "tabs"` part.
---@field id? string Identifies the part among its siblings when the body changes, so that a UI keeps fold and tab state. Unique among its siblings. Defaults to its position.
---@field layout? "stack"|"tabs" Arrangement of direct child `parts`. Defaults to `"stack"`. `"tabs"` requires at least one child part, each with a `title` and no `fold`.
---@field parts? jig.Part[] Nested child parts shown under this part, after its `bundle`. Parts nest at most 16 levels deep.
---@field file? jig.PartFile The file on disk that this part shows.
---@field actions? jig.PartAction[] Declarative action buttons attached to this part (at most 16).
---@field bundle? table<string, any> Map from MIME type (such as `"text/plain"`, `"text/x-diff"`, `"text/x-lua"`, `"image/png"`, `"application/vnd.jig.segments+json"`, or `"application/vnd.jig.input+json"`) to its payload. An image type accepts Base64 text, or a `jig.Media` of the same type.

---@class jig.PartFile A file on disk that a part shows.
---@field path string Absolute path.
---@field start? integer The number of the first line that the part shows. Nil when the part does not show the file's lines, as for a diff.
---@field highlights? jig.PartHighlight[] Highlighted line ranges.

---@class jig.PartHighlight A highlighted range of lines.
---@field start integer First line, 1-based.
---@field ["end"]? integer Last line, inclusive. Nil for a single line.
---@field note? string Note on the range.

---@alias jig.Body jig.Segment|jig.Part[]

---@class jig.ToolMethods Tool helpers exposed via `ctx.tools`.
---@field advance fun(args: table?, state: any?): any, string?, any Evaluates one stage and returns its result, failure message, and next state without starting a job or saving a checkpoint. Extension calls skip both tool hooks. Raises an error inside `rendercall`, `renderresult`, and `renderprogress`.
---@field execute fun(args: table?, callback: (fun(value: any): any)?): any, string? Runs every stage inline and returns the result and failure message. The result holds the tool's fields, or its text when it has none. Does not raise on tool failure. Extension calls run without showing in the UI and skip both tool hooks. Raises an error inside `rendercall`, `renderresult`, and `renderprogress`. `callback` receives each value that the tool outputs, or each event of a tool for MCP events, until it returns a value other than nil. That value ends the call and is its result. Without `callback`, the output is dropped.
---@field rendercall fun(args: table?): jig.Segment?, jig.Body? Returns the summary and body for `args` (a span list and a MIME-bundled part list for built-in tools, or the Lua renderer's return values for Lua tools). If the tool has no `rendercall`, returns the raw arguments.
---@field renderresult fun(result: { result: any, output: string }): jig.Segment?, jig.Body? Returns the summary and body for `result` (a span list and a MIME-bundled part list for built-in tools, or the Lua renderer's return values for Lua tools). If the tool has no `renderresult`, returns nil and a plain-text part list.
---@field renderprogress fun(info: { summary: string, progress: string }): jig.Segment? Formats live progress for a running call. Returns a span list or `nil`.

---@alias jig.ToolVisibility "both"|"direct"|"lua"|"deferred"

---@class jig.PromptTool Summary of one tool offered on a step, passed to `prompt(ctx)`.
---@field description string Tool description.
---@field visibility jig.ToolVisibility Where the tool is offered.
---@field background boolean Whether calls of the tool can run as background jobs.

---@class jig.PromptContext Context passed to a dynamic `prompt(ctx)` function on `jig.tool`.
---@field tools table<string, jig.PromptTool|table<string, jig.PromptTool>> Tools offered on this step, keyed by name.

---@class jig.Tool
---@field extends? string Existing registered tool to extend. Omitted fields inherit from that tool (including `name`, `description`, `icon`, `prompt`, `parameters`, `result`, `visibility`, `background`, `annotations`, `advance`, `rendercall`, `renderresult`, and `renderprogress`).
---@field name? string Standalone name or `namespace.name`. Required unless `extends` is set (defaults to the extended tool's name). Reusing an existing name replaces that tool.
---@field description? string Tool description sent to the model.
---@field icon? string|false Opaque UI icon name for calls of this tool. Pass `false` to clear an inherited icon.
---@field prompt? string[]|fun(ctx: jig.PromptContext): string[]? Markdown guideline lines added as bullets to the system prompt while registered, or a function that builds them from the tools offered on each step.
---@field parameters? table JSON Schema object for tool arguments. Each object schema's `properties` keys serialize in `required` order first, then remaining keys alphabetically. A property can set `visibility` to `"both"` (default) or `"lua"`. A `"lua"` property is left out of the schema sent to the model. A `background` property must be a boolean. Omit the flag to start a job only when a stage returns both a result and state.
---@field result? table JSON Schema for the final result, emitted in the tool's Lua stubs.
---@field visibility? jig.ToolVisibility Where the tool is offered: `"both"` (default), `"direct"` (model only), `"lua"` (inside `lua` only), or `"deferred"` (hidden until discovered).
---@field annotations? jig.ToolAnnotations Omitted hints inherit from the base tool.
---@field background? boolean Whether calls can run as background jobs. `true` (default) adds a `background` boolean parameter unless `parameters` declares one. `false` runs every call in the foreground.
---@field advance? fun(ctx: jig.ToolContext, args: table, state: any): any, string?, any Required unless inherited. Receives fresh arguments and nil or the previous state. Return a result, nil and an error, or a result (possibly nil), nil and the next JSON state. A resumed step may repeat.
---@field rendercall? fun(ctx: jig.CallRenderContext, args: table): jig.Segment?, jig.Body? Formats a tool call for UIs. Returns a one-line summary of the call and a body. Returning nil for the summary hides the call, its result and any child agent calls it starts. While `ctx.partial` is true, `args` holds only decoded top-level partial fields, `body` is ignored, and errors fall back silently to an empty summary. When `extends` is set and `rendercall` is omitted, inherits the extended tool's `rendercall`; otherwise shows raw arguments.
---@field renderresult? fun(ctx: jig.RenderContext, result: { result: any, output: string }): jig.Segment?, jig.Body? Formats a tool result for UIs. Returns a one-line summary of the result and a body. A plain string summary uses the muted role. Runs even when `step` returns `nil, err`, so check the type of `result.result` before indexing it. When `extends` is set and `renderresult` is omitted, inherits the extended tool's `renderresult`. Otherwise, the body is the output.
---@field renderprogress? fun(ctx: jig.RenderContext, info: { summary: string, progress: string }): jig.Segment? Formats live progress for a running call. Receives `{ summary, progress }` and returns a one-line segment or `nil` for default UI rendering. Inherited when `extends` is set and `renderprogress` is omitted.

---@class jig.ToolNamespace
---@field description? string Shared instructions for the model.
---@field visibility? jig.ToolVisibility Default visibility for members.
---@field collapse? boolean Summarize this namespace in the Lua tool description. Defaults to false.
---@field icon? string Default opaque UI icon name for members.

---@class jig.ToolRegistration
---@overload fun(tool: jig.Tool)
jig.tool = {}

---Optional defaults by namespace. Jig applies them at the end of initialization.
---@type table<string, jig.ToolNamespace>
jig.tool.namespaces = {}

---System prompt section: a string, or a table with array lines and named
---subsections. Top-level sections render as `<section>` tags and nested
---subsections render as Markdown headings.
---@alias jig.Section string|table<string|integer, jig.Section>

---@class jig.event.Tool Tool definition sent to the model for one request.
---@field description string
---@field parameters table JSON Schema object for tool arguments.
---@field prompt string[] Guidelines added to the system prompt.

---@class jig.event.StepMessage Message appended to one step without entering history or UI transcripts.
---@field name? string `namespace.name`. The `jig` namespace is reserved.
---@field text string Text sent to the model.

---@class jig.event.StepStart
---@field step integer The current step. The first step after the agent was quiescent is 1. `ctx.agent.limits.steps` holds the step limit, if any.
---@field cost number USD that the agent and the agents below it spent since the agent was quiescent. `ctx.agent.limits.cost` holds the cost limit, if any.
---@field prompt table<string, jig.Section> System prompt sections for the step. `jig` contains Jig's own sections: lines are the base prompt and subsections are `agents`, `context`, `directory`, `docs`, `sandbox` and `skills`. After hooks run, Jig adds `tools` to `jig`.
---@field tools table<string, jig.event.Tool|table<string, jig.event.Tool>> Offered tools keyed by name. The tools of a namespace are in a nested table, such as `tools.job.stop`. Set a tool or a namespace to nil to omit it from the step. Hooks cannot add new tools.
---@field messages (string|jig.event.StepMessage)[] Messages appended at the tail of this step only. Never stored in history or shown in UIs. A string is a message without a name.

---@class jig.event.StepEnd
---@field usage? jig.ReplyUsage Tokens from the final model request in this step.

---@class jig.Call
---@field id? string
---@field origin "model"|"script"|"extension"
---@field name string
---@field args? table

---@class jig.event.ToolCall: jig.Call

---@class jig.ToolUpdate
---@field content? jig.Content
---@field details? any
---@field progress? jig.Segment|false Replace progress, clear it with false, or omit it to keep the current line.

---@class jig.event.ToolYield
---@field call jig.Call
---@field result jig.ToolUpdate

---@class jig.event.ToolResult
---@field result? jig.Result The tool's result table. When set, `output` and `details` are nil.
---@field details? table Structured tool output when available. Editable to change the structured result returned to Lua callers.
---@field call jig.Call
---@field output? string Text output. Nil when `result` is set. Replacing it without updating `details` resets `details`, summary, and images.
---@field is_error boolean

---@class jig.event.SessionStart
---@field reason "new"|"resume"|"reload" Why the hook runs. A restart is a `"resume"`.

---@class jig.event.AgentSpawn

---@class jig.event.AgentQuiescent
---@field reason "completed"|"failed"|"stopped"|"limit" How the agent's work ended.
---@field limit? "steps"|"time"|"cost" The limit that ended the work. Set when `reason` is `"limit"`.

---@class jig.event.TurnStart

---@class jig.event.BeforeTurnEnd

---@class jig.event.TurnEnd

---@class jig.event.UiAttach Attaching UI metadata and options.
---@field name string UI name.
---@field accept string[] Accepted MIME types, in order of preference. An entry can be a pattern such as `"image/*"`. Types that are listed exactly precede those that a pattern matches.
---@field options table UI-specific options table. The values are data: a function fails the hook.

---@class jig.event.ChangeDirectory An agent's move to another working directory.
---@field old string The directory it left, an absolute path.
---@field new string The directory it moved to, an absolute path.

---@class jig.event.SurfaceView Updated active UI views for a live surface.
---@field id string Surface identifier.
---@field views jig.SurfaceView[] Active UI views displaying the surface.

---@class jig.ConverterInput Input passed to a registered converter's `convert` callback.
---@field mime? string Source MIME type (for example `"text/html"` or `"image/svg+xml"`), or `nil` for a fenced code block.
---@field lang? string Lowercase language of a fenced code block (for example `"dot"`), or `nil` for a MIME source.
---@field data string Raw source bytes. For a fenced code block, its text.
---@field path? string Path to the source artifact on disk, or `nil` for code blocks, surfaces, and memory-only (`--no-session`) sessions.
---@field to string Target MIME type the converter declared in `to`.
---@field options? any Options from the UI that requested the conversion, decoded from JSON. The bundled UIs send `{ theme_mode = "dark"|"light", roles = { normal = "#rrggbb", ... } }`, without the roles whose color is unknown.
---@field ui? string Name of the UI that requested the conversion (for example `"tui"`).

---@class jig.ConverterResult Converted representation returned by a converter.
---@field mime? string Output MIME type (defaults to the converter's `to`). Jig chooses converters by their declared `to`, so declare the type that the converter usually returns.
---@field data? string Raw bytes of the converted output (up to 5 MiB). Provide `data` or `path`.
---@field path? string Path to a file holding the converted output (up to 5 MiB), resolved relative to the calling agent's working directory. Provide `data` or `path`.

---@class jig.ConverterFrom Sources that a converter accepts. Requires `mime`, `lang`, or both. With both, either one can match.
---@field mime? string|string[] MIME type or pattern(s).
---@field lang? string|string[] Fenced code block language(s), matched without regard to case. A language cannot contain `/` or whitespace.

---@class jig.Converter Converter registered with `jig.converter`.
---@field from string|string[]|jig.ConverterFrom Source MIME type or pattern(s) this converter accepts (for example `"text/html"`, `"image/*"`, or `{ "text/html", "image/svg+xml" }`), or a table with `mime` and `lang` (for example `{ lang = "dot" }`).
---@field to string Concrete target MIME type this converter produces (for example `"image/png"` or `"text/markdown"`).
---@field convert fun(ctx: jig.Context, input: jig.ConverterInput): (string|jig.ConverterResult)? Converts `input` to the `to` type. Return raw bytes, `{ data = ... }`, `{ path = ... }`, or `nil` to pass to the next matching converter.

---Registers a converter for MIME types or fenced code blocks. Only available during init.
---Among converters whose `to` type suits the UI equally well, the first registered runs first.
---@param converter jig.Converter
function jig.converter(converter) end

---@class jig.AttachmentItem Normalized or returned completion candidate.
---@field value string Full value without the trigger prefix.
---@field label? string Optional primary label shown in the completion menu.
---@field description? string Optional secondary description shown alongside the label.
---@field icon? string Optional UI icon name or raw SVG string.

---@class jig.AttachmentCompletion Completion result returned by `complete(ctx, query)`.
---@field items? (string|jig.AttachmentItem)[] Ordered completion candidates.
---@field separators? string[] Literal separators for this list. The UI filters after the last separator.
---@field incomplete? boolean Request another search after typing pauses.

---@class jig.Attachment Resolved reference attachment returned by `resolve(ctx, value)`.
---@field content string Raw UTF-8 text or image bytes (up to 256 KiB for text, 5 MiB for images).
---@field mime? string Optional concrete MIME type (supported image MIME types become native image blocks).
---@field icon? string Optional UI icon name or raw SVG string.
---@field summary? jig.Segment Optional UI summary shown alongside the reference identifier.
---@field body? jig.Part[] Optional custom UI body rendered when expanded.

---@class jig.AttachmentProvider Attachment provider registered with `jig.attachment`.
---@field extends? string Existing provider name to inherit from.
---@field name? string Provider name (lowercase letters, digits, and underscores). Defaults to `extends` when omitted.
---@field prefix? string Trigger prefix without whitespace or control characters. Defaults to `extends` when omitted.
---@field description? string Optional description shown in completion menus.
---@field icon? string|false Optional UI icon name or raw SVG string, or `false` to clear.
---@field complete? (fun(ctx: jig.Context, query: string): (string|jig.AttachmentItem)[]|jig.AttachmentCompletion)|false Completion callback, or `false` to clear an inherited callback.
---@field resolve? (fun(ctx: jig.Context, value: string): (string|jig.Attachment)?, string?)|false Reference resolution callback, or `false` to clear an inherited callback.

---@class jig.AttachmentHandle Provider captured by `jig.attachments[name]`.
---@field name string Provider name.
---@field prefix string Trigger prefix.
---@field description string Provider description.
---@field icon? string Optional icon name or raw SVG string.
---@field complete? fun(ctx: jig.Context, query: string): (string|jig.AttachmentItem)[]|jig.AttachmentCompletion Captured original `complete` callback.
---@field resolve? fun(ctx: jig.Context, value: string): (string|jig.Attachment)?, string? Captured original `resolve` callback.

---Registers an attachment provider during init.
---@param provider jig.AttachmentProvider
function jig.attachment(provider) end

---Capture a provider before extending it. Lua callbacks can suspend in the caller's context.
---@type table<string, jig.AttachmentHandle?>
jig.attachments = {}

---Adds a hook during init. Hooks run in registration order. Mutate `event` to
---change the outcome; each hook gets the changes from earlier hooks.
---
---Built-in events have bare names without dots. Extension events use
---`"namespace.name"` with lowercase identifier segments; the `"jig"` namespace
---is reserved.
---
---`step_start` runs before each step's model request and can edit sections in
---`event.prompt`, tools in `event.tools`, and the messages appended to the
---request in `event.messages` for that step.
---`step_end` runs when a step ends, after the model's reply and any tool calls
---finish, including after an interrupt.
---`tool_call` can return a string reason to block the call, or a dialog
---handle to wait for user input. A cancelled dialog or failing callback blocks
---the call.
---Tool hooks run for model and script calls. A failed call hook blocks
---execution. Failed yield and result hooks withhold the current value.
---After an interrupt, Jig stops long `tool_result` hooks and withholds the
---result. Errors in other hooks make no change.
---`session_start` runs when a session starts or resumes, and after a reload of
---the configuration. The next turn waits for it.
---`agent_spawn` runs once for each new agent, before its first turn's
---`turn_start` hooks. It skips resumed agents that already have a reply.
---`agent_quiescent` runs each time an agent becomes quiescent: its turn and
---background jobs ended and no input would start a turn. The agent does not
---wait for it, an interrupt does not stop it within the hook time limit, and
---dialogs opened from it do not mark the agent as waiting.
---`turn_start` runs when a turn of any agent or a manual compaction starts,
---before its first request. `turn_end` runs when the turn ends and the agent is
---idle, including after an interrupt. A prompt or event that waits when the
---model replies continues the turn. `before_turn_end` runs when the model replies
---and nothing waits. It can return a prompt to continue the turn. It does not
---run after an interrupt or after 8 continuations in a row.
---`ui_attach` runs when a UI attaches and can change `event.options`.
---`change_directory` runs after an agent moves to another directory with the
---cd tool, or after a UI moves it.
---@overload fun(event: "step_start", hook: fun(ctx: jig.Context, event: jig.event.StepStart))
---@overload fun(event: "step_end", hook: fun(ctx: jig.Context, event: jig.event.StepEnd))
---@overload fun(event: "tool_call", hook: fun(ctx: jig.Context, event: jig.event.ToolCall): (string|jig.Dialog)?)
---@overload fun(event: "tool_yield", hook: fun(ctx: jig.Context, event: jig.event.ToolYield))
---@overload fun(event: "tool_result", hook: fun(ctx: jig.Context, event: jig.event.ToolResult))
---@overload fun(event: "session_start", hook: fun(ctx: jig.Context, event: jig.event.SessionStart))
---@overload fun(event: "agent_spawn", hook: fun(ctx: jig.Context, event: jig.event.AgentSpawn))
---@overload fun(event: "agent_quiescent", hook: fun(ctx: jig.Context, event: jig.event.AgentQuiescent))
---@overload fun(event: "turn_start", hook: fun(ctx: jig.Context, event: jig.event.TurnStart))
---@overload fun(event: "before_turn_end", hook: fun(ctx: jig.Context, event: jig.event.BeforeTurnEnd): string?)
---@overload fun(event: "turn_end", hook: fun(ctx: jig.Context, event: jig.event.TurnEnd))
---@overload fun(event: "ui_attach", hook: fun(ctx: jig.Context, event: jig.event.UiAttach))
---@overload fun(event: "change_directory", hook: fun(ctx: jig.Context, event: jig.event.ChangeDirectory))
---@overload fun(event: "surface_view", hook: fun(ctx: jig.Context, event: jig.event.SurfaceView))
---@overload fun(event: string, hook: fun(ctx: jig.Context, event: table))
---@param event "step_start"|"step_end"|"tool_call"|"tool_yield"|"tool_result"|"session_start"|"agent_spawn"|"agent_quiescent"|"turn_start"|"before_turn_end"|"turn_end"|"ui_attach"|"change_directory"|"surface_view"|string
---@param hook function
function jig.on(event, hook) end

---Emits an extension event (`namespace .. "." .. name`) to all registered
---handlers in registration order, passing a host context and `event` (default
---`{}`). Handlers mutate `event` in place; return values are ignored. A
---failing handler emits an error notice and later handlers continue. Returns
---`event`.
---@param namespace string Extension namespace (`[a-z][a-z0-9_]*`, cannot be `"jig"`).
---@param name string Event name within the namespace (`[a-z][a-z0-9_]*`).
---@param event? table Payload table mutated by handlers. Defaults to `{}`.
---@return table
function jig.emit(namespace, name, event) end

---@class jig.NotifyAlert Plain-text OS/terminal notification payload.
---@field title? string Optional short notification title.
---@field body string Non-empty plain-text notification body.

---@class jig.NotifyOptions Options passed to `jig.notify`.
---@field level? "info"|"warning"|"error" Notice level. Defaults to `"info"`.
---@field alert? boolean|jig.NotifyAlert Sends an OS/terminal notification in addition to (or without) a transcript notice. Pass `true` to reuse the plain text of `content`, or `{ title?, body }` for explicit plain text.

---Shows a notice to the user and/or sends an OS/terminal notification.
---`content` is what appears in the transcript: a string, a styled segment,
---a MIME bundle table (such as `{ ["text/markdown"] = "...", ["text/plain"] = "..." }`),
---or `nil`/empty string to skip the transcript (useful with `opts.alert`).
---@param content string|jig.Segment|table<string, any>|nil
---@param level_or_opts? "info"|"warning"|"error"|jig.NotifyOptions
---@param opts? jig.NotifyOptions
function jig.notify(content, level_or_opts, opts) end

---@class jig.Timer Handle for a scheduled timer.
---@field id integer
---@field cancel fun(self: jig.Timer) Cancels the timer. Does nothing if the timer already ended or was canceled.

---Schedules `fn(ctx)` to run once after `seconds` (a finite non-negative number).
---The callback runs with a base context (no `ctx.agent`) and a 10-second CPU budget.
---@param seconds number
---@param fn fun(ctx: jig.Context)
---@return jig.Timer
function jig.after(seconds, fn) end

---Schedules `fn(ctx)` to run repeatedly every `seconds` (a finite positive number).
---Each next tick is scheduled `seconds` after the previous tick finishes, so missed
---ticks run once. Errors report a notice and ticking continues until `cancel()`.
---@param seconds number
---@param fn fun(ctx: jig.Context)
---@return jig.Timer
function jig.every(seconds, fn) end

---@class jig.Levels Provider values for each thinking level. Omit unsupported levels. For "anthropic_messages", `off` sets `thinking.type` (such as "disabled" or "between_tools"). Other levels set adaptive thinking effort.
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
---@field strict_tools? boolean Sends eligible tool schemas with `strict: true`. Default: false.

---@class jig.ResponsesOptions Options of the OpenAI Responses API.
---@field store? boolean Lets the server keep the reply. Default: false (thinking is sent back encrypted in each request).
---@field strict_tools? boolean Sends eligible tool schemas with `strict: true`. Default: true.
---@field websocket? boolean Uses the Responses WebSocket endpoint (`response.create`) instead of HTTP/SSE. Default: false (enabled automatically for `ws://` and `wss://` URLs).

---@class jig.AnthropicOptions Options of the Anthropic Messages API.
---@field threads? boolean Keeps the conversation in a message thread on the server, so that each request sends only the new messages. Default: false.
---@field strict_tools? boolean Sends eligible tool schemas with `strict: true` (up to Anthropic's 24-optional-parameter budget). Default: true.
---@field eager_input_streaming? boolean Sends `eager_input_streaming: true` on tool definitions for incremental argument streaming. Default: true.

---@class jig.Model
---@field id? string The model's name in the provider's API. The default is the name of the model.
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
---@field cache_ttl? integer Prompt cache TTL in seconds. Inherits from the provider when omitted, or defaults by API shape. Set to `0` to disable idle cache warming for this model.
---@field images? boolean Whether the model accepts images (such as screenshots from `read`). Defaults to false, sending a text note instead.

---@alias jig.Shape
---| "chat_completions" # The OpenAI chat completions API.
---| "anthropic_messages" # The Anthropic Messages API. The credential goes in an `x-api-key` header by default.
---| "openai_responses" # The OpenAI Responses API.
---| "gemini" # The Google Gemini API of Google AI Studio. The URL is the `streamGenerateContent?alt=sse` endpoint of the model. The credential goes in an `x-goog-api-key` header by default.
---| "openai_transcriptions" # The OpenAI Audio Transcriptions API. The credential goes in an `Authorization: Bearer` header by default.
---| "system_one" # The System One API of Clef classifiers. The credential goes in an `Authorization: Bearer` header by default.
---| "gemini_decisions" # The Google Gemini Decisions API. The credential goes in an `x-goog-api-key` header by default.
---| "deepgram_listen" # Deepgram's recorded audio API. The credential goes in an `Authorization: Token` header by default.

---@class jig.Provider
---@field shape? jig.Shape The shape of a model that sets none. The default is "chat_completions".
---@field url string Provider URL. `${NAME}` expands environment variable NAME, or else the value that `jig auth login` stored for NAME; `${NAME:-text}` falls back to `text` when there is no value or the value is empty.
---@field session_header? string The header that carries the id of the session.
---@field headers? table<string, string> A value is expanded as `url` is.
---@field credential_header? jig.CredentialHeader Where the credential goes. The default is an `Authorization: Bearer` header, or the header of the shape. A header in `headers` with the same name wins.
---@field chat_completions? jig.ChatCompletionsOptions
---@field responses? jig.ResponsesOptions
---@field anthropic? jig.AnthropicOptions
---@field cache_ttl? integer Default prompt cache TTL in seconds for models that omit `cache_ttl`.
---@field models? table<string, jig.Model> The models by name. One here takes the place of a model of the catalog with the same name.
---@field catalog? jig.Catalog Where more models come from.

---@class jig.CredentialHeader
---@field name string
---@field scheme? string Comes before the credential, with a space, as "Bearer" does. Without it, the header holds the credential alone.

---@class jig.CatalogModel Normalized model metadata from `jig.models.catalog`.
---@field id string Model ID in the global catalog.
---@field context_window? integer Context window in tokens, when known.
---@field max_output? integer Maximum output tokens, when known.
---@field cost? jig.ModelCost Pricing per million tokens, when known.
---@field images boolean Whether the model accepts images.
---@field reasoning boolean Whether the model supports reasoning.
---@field levels? jig.Levels Reasoning effort mapping, when known.
---@field cache_ttl? integer Prompt cache TTL in seconds, when known.

---Read-only view of the global model catalog (`jig.models.catalog`), indexed by provider name.
---Valid only during a provider `catalog.parse` call.
---@alias jig.ModelCatalog table<string, table<string, jig.CatalogModel>>

---@class jig.Catalog A remote list of models. Jig caches a copy on startup and refreshes it in the background.
---@field url string Catalog URL, resolved and expanded against the provider URL. Same-origin URLs receive the provider's headers and credentials.
---@field headers? table<string, string> Sent with the request, expanded as the headers of the provider.
---@field credential? boolean Send the provider's credential also to a URL at another origin. Default: false.
---@field parse? fun(doc: any, catalog: jig.ModelCatalog): table<string, jig.Model> Parses the decoded JSON body into models. Provider parsers also receive a read-only view of the global model catalog. The default reads the OpenAI `{ data = { { id = ... } } }` form, the Gemini `{ models = { ... } }` form for a `gemini` provider, and the models.dev form for `jig.models.catalog`.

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
---@field call? integer The number that jig gives the `bash` call that started the command, or nil when unset.

---@alias jig.SandboxCallbackDecision
---| jig.SandboxDecision
---| jig.Dialog # Pauses until the dialog closes. Runs with base rules if allowed. Canceling denies the command.
---| { [1]: jig.Dialog, [2]?: jig.SandboxRules } # Pauses until the dialog closes. Runs with these rules merged with the base policy if allowed. Canceling denies the command.

---@class jig.Sandbox: jig.SandboxRules
---@field commands? table<string, jig.SandboxDecision|fun(ctx: jig.Context, run: jig.SandboxRun): jig.SandboxCallbackDecision?> Per-command rules by command name. A function decides each time the command starts, may yield on waiting calls, and returns a decision, a dialog handle, `{ dialog, rules }`, or nil for base rules.

---@alias jig.SandboxDecision
---| jig.SandboxRules # Rules merged with the base policy. On equal prefix length, command rules override base rules.
---| "deny" # Rejects the command.
---| { [1]: "deny", [2]?: { reason?: string } } # Rejects the command and sends `reason` to the model.
---| "ask" # Prompts the user and runs with base rules if allowed.
---| { [1]: "ask", [2]?: jig.SandboxRules } # Prompts the user and runs with these rules merged with the base policy if allowed.

-- Data settings. Jig sets them to their defaults before init.lua runs and
-- reads them after, so plain Lua edits apply.

---Resources that every agent finds. A list set to `nil` is empty.
jig.resources = {}

---Context file names read from the configuration directory and every directory
---from `/` down to the working directory.
---@type string[]
jig.resources.context = { "AGENTS.md" }

---Skill search directories, highest priority first. `~/` expands to the home
---directory. Relative paths resolve from the working directory. Defaults to
---`.agents/skills`, `$XDG_DATA_HOME/jig/skills`, `$XDG_CONFIG_HOME/jig/skills`
---and `~/.agents/skills`.
---@type string[]
jig.resources.skills = {}

---@class jig.DefaultAgent
---@field tools? string[] Registered tool names. A list of only `"+name"` and `"-name"` entries adds and removes tools from the parent agent's tools. Omit to use the parent agent's tools.
---@field model? string Model as `provider/name`. Omit to use the model that the parent agent runs with.
---@field thinking? "off"|"low"|"medium"|"high"|"max" Thinking level. Omit to use the level that the parent agent runs with.
---@field limits? jig.WorkLimits Limits on the agent's work.
---@field prompt? string System prompt in place of Jig's base prompt. Omit to use the parent agent's prompt.

---@class jig.Agent: jig.DefaultAgent
---@field description? string When to use the agent. An agent other than `default` needs one, here or in its file.

---@class jig.Agents: { [string]: jig.Agent }
---@field default jig.DefaultAgent The root agent and the `agent.spawn` tool's default.

---Agents by name. A field here overrides that field in the agent's Markdown
---file or in the built-in agent. A name with no file adds an agent. An
---optional field that an agent leaves unset takes the parent agent's value
---when the agent starts. The root agent has no parent and uses the session's
---values.
---@type jig.Agents
jig.agents = { default = {} }

---@class jig.Limits
---@field depth? integer How many levels of agents the root agent can have below it. An agent at this depth does not get the `agent.spawn` tool. `0` turns off all `agent.*` tools; `nil` removes the limit.
---@field agents? integer Maximum active (non-quiescent) child agents in the session tree. `nil` removes the limit.
---@field jobs? integer Maximum running background jobs across the session. `nil` removes the limit.
---@field idle? integer Seconds after which a session stops while no UI is attached and no turn, background job, queued prompt, or dialog is active. The minimum is `1`. The default is `14400` for a saved session and `nil` with `--no-session`. `nil` removes the limit.

---Limits for the whole session.
---@type jig.Limits
jig.limits = { depth = 2, agents = 64, jobs = 64, idle = 14400 }

---@class jig.LuaLimits
---@field memory integer Memory cap in bytes for one `lua` VM. Defaults to `67108864` (64 MiB).
---@field output_bytes integer Maximum output bytes captured from `print` and return values. Defaults to `51200`.
---@field output_lines integer Maximum output lines captured from `print` and return values. Defaults to `2000`.
---@field calls integer Maximum nested tool calls per `lua` script. Defaults to `200`.
---@field model_calls integer Maximum `jig.models.*` calls per `lua` script. Defaults to `50`.
---@field store_bytes integer Maximum total bytes that `jig.store` accepts in a session. Defaults to `8388608` (8 MiB).

---Resource limits for the built-in `lua` tool.
---@type jig.LuaLimits
jig.lua = {
  memory = 67108864,
  output_bytes = 51200,
  output_lines = 2000,
  calls = 200,
  model_calls = 50,
  store_bytes = 8388608,
}

---@class jig.Compaction
---@field auto boolean Compact by itself when the context of the last request is above the context window less `reserve`.
---@field reserve integer Tokens kept free below the context window.
---@field keep_recent integer Tokens at the end of the conversation that stay word for word.
---@field model? string The model that writes the summary. The default is the model of the session.
---@field thinking? "off"|"low"|"medium"|"high"|"max" The level of `model`. The default is the level of the session.
---@field prompt? string Replaces the instructions that ask for the summary.

---When and how a summary takes the place of the older part of the
---conversation. A model can set its own `reserve` and `keep_recent`. Jig lowers
---both for a model with a small context window.
---@type jig.Compaction
jig.compaction = { auto = true, reserve = 16384, keep_recent = 20000 }

---@class jig.McpOAuth OAuth 2.1 client overrides for an HTTP MCP server.
---@field client_id? string Pre-registered OAuth client ID. Skips Dynamic Client Registration.
---@field client_secret? string OAuth client secret. Expands `${NAME}`.
---@field scopes? string[] OAuth scopes to request instead of server-advertised defaults.

---@class jig.McpServer Model Context Protocol server over HTTP or stdio. Tools are named `<server>.<tool>`. Each event type is a tool named `<server>.watch_<event>`.
---@field url? string HTTP/HTTPS endpoint URL. Mutually exclusive with `command`. Expands `${NAME}`.
---@field headers? table<string, string> Extra HTTP headers for HTTP servers. Values expand `${NAME}`. An explicit `Authorization` header disables OAuth.
---@field oauth? jig.McpOAuth OAuth 2.1 overrides for HTTP servers.
---@field command? string[] Command and arguments for a stdio server. Mutually exclusive with `url`.
---@field env? table<string, string> Extra environment variables for stdio servers. Values expand `${NAME}`. Always passed even when sandboxed.
---@field cwd? string Working directory for a stdio server. Relative paths resolve from the session working directory. Defaults to the session working directory.
---@field sandbox? boolean|jig.SandboxRules Sandbox override for a stdio server when `jig.sandbox` is active. Defaults to the agent sandbox. `false` disables sandboxing.
---@field tools? string[] Raw server tool names to expose. Default exposes all tools.
---@field events? string[] Raw server event names to expose, independent of `tools`. Default exposes all events.
---@field collapse? boolean Summarize the namespace in the Lua tool description. Defaults to true.
---@field defer? boolean Connect when an agent first calls one of the tools. Applies once the tool list is saved. `false` connects at startup. Defaults to true.
---@field connect_timeout? number Seconds to wait for a connection to the server. Does not limit logins or tool calls. Defaults to `60`.
---@field visibility? "both"|"direct"|"lua"|"deferred" Where this server's tools are offered. Defaults to `"lua"`.
---@field description? string Short summary of what this server provides. Overrides the server's own `instructions`.
---@field icon? string Opaque UI icon name inherited by every tool registered from this server.

---MCP servers by name. Jig connects to a server when an agent first calls one
---of its tools. It connects in the background on startup if the server has no
---saved tool list or sets `defer = false`. A request
---waits up to 5 seconds for pending connections. Later requests include the
---tools of slower servers once they connect. Servers waiting on interactive
---OAuth login do not block prompts.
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
---@field command? string[] Program and arguments whose stdout is the credential, such as `{ "pass", "show", "cloud" }`. Jig does not use a shell. Runs once per core outside the sandbox.
---@field env? string Environment variable holding the credential.

---Provider credential sources by provider name. A provider with no entry here
---and no stored credential sends no credential. A provider with a missing
---required credential is unavailable.
---@type table<string, jig.Auth>
jig.auth = { ["workers-ai"] = { env = "CLOUDFLARE_API_TOKEN" }, ["cloudflare-ai-gateway"] = { env = "CLOUDFLARE_API_TOKEN" } }

---@class jig.VarReadOptions
---@field agent? string Target agent ID or `/N` shorthand (`/0` for root). When omitted, accesses session variables. Beware passing `agent = ctx.agent and ctx.agent.id` outside an agent callback, which silently falls back to session variables.

---@class jig.VarOptions: jig.VarReadOptions
---@field persist? boolean When true, save this variable in the journal so it survives restarts. Session listings include persisted session variables.

---Session and agent variables (extensions only). UIs fall back to session variables for every agent.
jig.vars = {}

---Returns the value of `name` for the session or for `opts.agent`, or nil when unset. Agent reads do not fall back to session variables. Returns nil and an error string for an unknown agent or when `opts.agent` is given before a session starts.
---@param name string
---@param opts? jig.VarReadOptions
---@return any, string?
function jig.vars.get(name, opts) end

---Sets `name` to a JSON-encodable `value`, or removes it when `value` is nil. Pass `{ persist = true }` to save the value in the journal. Returns `true` on success, or nil and an error string for an unknown agent or when `opts.agent` is given before a session starts.
---@param name string
---@param value any
---@param opts? jig.VarOptions
---@return boolean?, string?
function jig.vars.set(name, value, opts) end

---Returns a table of variables for the session or for `opts.agent`, keyed by name. Returns nil and an error string for an unknown agent or when `opts.agent` is given before a session starts.
---@param opts? jig.VarReadOptions
---@return table<string, any>?, string?
function jig.vars.list(opts) end

---Custom system prompt sections added to every request. Naming a section `jig`
---is an error because `jig` is reserved for Jig's built-in sections.
---@type table<string, jig.Section>
jig.prompt = {}

---@class jig.Attrs How a span looks. A UI assigns each role its colors.
---@field role? "normal"|"muted"|"accent"|"added"|"removed"|"warning"|"error"|"hint"
---@field bold? boolean
---@field italic? boolean
---@field prefix? boolean Text at the start of a line that is not content, such as a line number. Wrapped lines align after it. Selection leaves it out.

---@alias jig.Span string|{ [1]: string, [2]: jig.Attrs? } A piece of text: plain, or `{ "text", { bold = true } }`.

---@alias jig.Segment string|jig.Span[] One piece of a row: a text, or a list of spans.

---@class jig.Usage Session token and cost usage.
---@field input integer Uncached prompt tokens.
---@field output integer Reply tokens, including thinking tokens.
---@field cache_read integer Prompt tokens served from cache.
---@field cache_write integer Prompt tokens written to cache.
---@field cost number Total cost in USD at current configured prices (excludes unpriced models).
---@field unpriced integer Count of used models without configured prices.
---@field models table<string, jig.ModelUsage> Per-model usage keyed by `provider/name`, including child agents.
---@field cache_hit? number Fraction of prompt tokens served from cache (0 to 1), or nil if none sent.
---@field context? { tokens: integer, window: integer } Current conversation token count and model context window, or nil if unknown.

---@class jig.ModelUsage Token and cost usage for a single model.
---@field input integer
---@field output integer
---@field cache_read integer
---@field cache_write integer
---@field cost? number In USD. Nil when the model has no price.

---Token and cost usage for `opts.agent` (default root in extensions, calling agent in `lua` tool scripts) and optionally its descendants. Returns nil and an error string for an unknown agent or when no session is active.
---@param opts? jig.UsageOptions
---@return jig.Usage?, string?
function jig.usage(opts) end

-- Dialogs, surfaces, and UI option helpers.
jig.ui = {}

jig.ui.surfaces = {}

---@class jig.SurfaceSpec Surface content passed to `jig.ui.surfaces.set`.
---@field title? string Heading shown above the surface.
---@field body jig.Body Surface body (plain text, styled spans, or content parts).
---@field data? any Optional JSON-encodable data payload for interactive HTML/SVG views.
---@field actions? string[] Optional allowlist of session action names callable from this surface.

---@class jig.SurfaceOptions Options for `jig.ui.surfaces.set`.
---@field persist? boolean Keep the surface across session resume. Defaults to false.
---@field open? boolean Request attached UIs to open or show the surface pane. Defaults to false.

---@class jig.SurfaceView One active UI view displaying a surface.
---@field ui string Name of the attached UI (such as `"tui"` or `"web"`).
---@field cols? integer Character columns available to the surface body.
---@field rows? integer Character rows available to the surface body.
---@field width? integer Pixel width available to the surface body.
---@field height? integer Pixel height available to the surface body.

---@class jig.Surface Current state of a surface returned by `get` and `list`.
---@field id string Surface identifier.
---@field agent string Id of the agent that owns the surface: the agent that last updated it, or the root agent when extension Lua updated it.
---@field title string Heading shown above the surface.
---@field body jig.Part[] Content parts rendered for the surface.
---@field data? any Decoded JSON data payload, or nil when absent.
---@field actions string[] Allowed session action names.
---@field version integer Monotonic revision number starting at 1.
---@field views jig.SurfaceView[] Active UI views displaying the surface.

---Creates, updates, or removes a named surface. Passing `nil` for `surface` removes it.
---@param id string
---@param surface jig.SurfaceSpec?
---@param opts? jig.SurfaceOptions
function jig.ui.surfaces.set(id, surface, opts) end

---Returns the current state of surface `id`, or nil if absent.
---@param id string
---@return jig.Surface?
function jig.ui.surfaces.get(id) end

---Returns all live surfaces in creation order.
---@return jig.Surface[]
function jig.ui.surfaces.list() end

---@class jig.Option An option of a question: a string, or a table.
---@field label string
---@field description? string Shown after the label, muted.
---@field value? any The answer when the user chooses this option. Defaults to the label.
---@field input? boolean|{ value?: string, placeholder?: string } Lets the user type the answer. The answer is the typed text.

---@class jig.Question A question of a dialog.
---@field header? string A short name for the question, such as for a tab.
---@field text? jig.Segment What the question asks.
---@field options (string|jig.Option)[]
---@field multiple? boolean Lets the user choose more than one option.
---@field selected? integer|integer[] The options chosen at first, counting from 1.

---@class jig.Dialog Handle for an open dialog.
---@field id integer
---@field close fun(self: jig.Dialog) Closes the dialog without an answer.
---@field wait fun(self: jig.Dialog): any[]? Waits for the user and returns the answer that `execute` receives, or nil if the dialog is cancelled or closed.

---@class jig.DialogSpec Definition passed to `jig.ui.dialog`.
---@field items jig.Question[] The questions that the user answers together.
---@field activity? string The status text shown while the dialog is open, such as "Waiting for review". Defaults to "Waiting for input".
---@field execute? fun(ctx: jig.Context, answer: any[]?): string? Receives the answer, or nil on cancel. The answer is a list with the answer to each item: the value of the chosen option, or a list of values when `multiple` is set.

---Opens a dialog.
---@param dialog jig.DialogSpec
---@return jig.Dialog
function jig.ui.dialog(dialog) end

---@class jig.UiActionOptions
---@field ui? integer The id of the one UI that runs the action, from `jig.ui.list`.
---@field execute? fun(ctx: jig.Context, result: jig.UiResult) Runs for each result as it arrives.

---@class jig.UiResult One UI's outcome of a UI action.
---@field ui integer The id of the UI.
---@field name string The name of the UI.
---@field result? any The decoded JSON value that the action returned. Nil when the action returns nothing or JSON null.
---@field error? string Set when the action failed, or when the UI detached or the core stopped before it replied.

---@class jig.UiCall A running UI action.
---@field id integer
local UiCall = {}

---Returns an iterator over the results in the order they arrive. Each UI
---that runs the action delivers one result. The loop waits for each result
---where `dialog:wait` can wait. Leaving the loop early cancels the call.
---@return fun(): jig.UiResult?
function UiCall:results() end

---Cancels the call. UIs that did not reply yet can stop the action, and
---their results do not arrive.
function UiCall:cancel() end

---Asks UIs to run the UI action named `"<ui>.<action>"` (such as
---`"tui.open_editor"`) with optional JSON-encodable `args`. With
---`opts.ui`, asks that UI. Inside a `jig.action` callback invoked by a
---UI, asks that UI. Otherwise asks every attached UI that declares the
---action. Returns nil and an error when no such UI is attached. Ignoring
---the call leaves the action running.
---@param name string
---@param args? table
---@param opts? jig.UiActionOptions
---@return jig.UiCall? call
---@return string? err
function jig.ui.action(name, args, opts) end

---@class jig.Ui An attached UI.
---@field id integer
---@field name string Such as `"tui"` or `"web"`.
---@field actions string[] The names of the UI actions that it declares.
---@field accept string[] Accepted MIME types, in order of preference. An entry can be a pattern such as `"image/*"`. Types that are listed exactly precede those that a pattern matches.

---Returns the attached UIs in the order they attached.
---@return jig.Ui[]
function jig.ui.list() end

---@class jig.Action Currently available action.
---@field name string Such as `"interrupt"` or `"tool_background"`.
---@field label string Human-readable label.
---@field description? string Optional longer description shown in UI action pickers.
---@field trigger? fun(): boolean Runs the action for the context's agent, or for its running call in `ctx.calls`. Returns false if it can no longer run. Only present in `ctx.actions` and `ctx.calls`.

---@class jig.RunningCall A running call in `ctx.calls`.
---@field id string The call's id.
---@field name string The name of the tool.
---@field actions table<string, jig.Action> The call's actions: `tool_stop`, and `tool_background` when the tool can run in the background.

---@class jig.ActionOption One selectable choice for an action parameter.
---@field label string Human-readable choice label.
---@field detail? string Optional muted detail shown beside the label.
---@field value? any JSON-encodable value submitted in `args[param.name]`. Defaults to `label`.

---@class jig.ActionOptionsResult Dynamic choices and defaults returned by a parameter's `options` callback.
---@field options? (string|jig.ActionOption)[] Available choices.
---@field selected? integer|integer[] 1-based initial selection index or list of indices.
---@field value? string Initial text value.
---@field placeholder? string Placeholder text.

---@class jig.ActionParam Declarative parameter specification for `jig.action`.
---@field name string Key in the `args` table passed to `execute`.
---@field label? string Prompt heading. Defaults to `name`.
---@field description? string Optional prompt description.
---@field required? boolean Whether callers must supply a value (default `true`).
---@field prompt? boolean Whether interactive callers prompt for this parameter when absent (defaults to the value of `required`).
---@field placeholder? string Placeholder text for text or custom input.
---@field value? string Initial text value.
---@field options? (string|jig.ActionOption)[]|fun(ctx: jig.Context, args: table): ((string|jig.ActionOption)[]|jig.ActionOptionsResult)? Static choices or an asynchronous resolver invoked via `action_options` with earlier parameter values in `args`.
---@field selected? integer|integer[] 1-based initial selection index or list of indices for static choices.
---@field multiple? boolean Whether multiple choices can be selected.
---@field custom? boolean Whether the user may enter custom text alongside choices.
---@field skipsingle? boolean Whether a single non-custom choice is selected automatically without prompting.

---@class jig.ActionSpec Definition passed to `jig.action`.
---@field name string Unique action name, as `namespace.name`. Each part starts with a lowercase letter and contains only lowercase letters, digits, and underscores. The namespace `jig` is reserved.
---@field label? string Short human-readable label. Required unless `hidden` is `true`.
---@field description? string Optional longer description.
---@field hidden? boolean Whether to omit the action from direct user pickers such as command palettes (default `false`).
---@field ui? string|string[] Restricts this action to UIs whose attach name matches (omitted means every UI).
---@field params? jig.ActionParam[] Ordered declarative parameters collected by UIs before `execute` runs and validated by the core on `action_run`.
---@field execute fun(ctx: jig.Context, args: table?): any Runs asynchronously when invoked from a UI or `ctx.actions`. Any JSON-encodable return value is sent back in the `action_run` response.

---Registers a named action exposed to UIs and `ctx.actions`.
---Registering an existing name replaces it.
---@param action jig.ActionSpec
function jig.action(action) end

---@class jig.Paths Paths used by Jig. Any path Jig cannot determine is nil.
---@field config? string Configuration directory containing init.lua.
---@field sessions? string Session files directory.
---@field program? string Path to the Jig binary.
---@field docs? string Installed documentation directory.
---@field data? string Data directory of Jig and its extensions, such as `~/.local/share/jig`.
---@field state? string State directory of Jig and its extensions, such as `~/.local/state/jig`.
---@field socket? string Path to this core's listening Unix socket, populated once the core is listening (nil during init or when unavailable).

---Paths used by Jig, useful in sandbox rules.
---@type jig.Paths
jig.paths = {}

---Host operating system and CPU architecture.
jig.platform = {}

---Operating system name, such as `"macos"` or `"linux"`.
---@type string
jig.platform.os = ""

---CPU architecture name, such as `"aarch64"` or `"x86_64"`.
---@type string
jig.platform.arch = ""

---@class jig.ToolAnnotations Semantic hints about a tool's effects (for example, from MCP `annotations`). Unspecified fields are nil.
---@field title? string
---@field readonly? boolean
---@field destructive? boolean
---@field idempotent? boolean
---@field open_world? boolean

---@class jig.ToolInfo
---@operator call(table?, (fun(value: any): any)?): any, string?
---@field name string
---@field description string
---@field icon? string Opaque UI icon name for calls of this tool, or nil when unset.
---@field prompt string[]|fun(ctx: jig.PromptContext): string[]?
---@field parameters table The JSON schema of the arguments.
---@field result? table JSON Schema for the result returned to Lua callers.
---@field visibility jig.ToolVisibility Where the tool is offered (`"both"`, `"direct"`, `"lua"`, or `"deferred"`).
---@field background boolean Whether calls of the tool can run as background jobs.
---@field annotations jig.ToolAnnotations Semantic hints about the tool's effects.

---Each lookup returns a fresh callable table. Its __call metamethod invokes
---the implementation registered at lookup time.
---Look up MCP tools inside the callback once their server connects.
---Actions, attachment callbacks, tool hooks, tool bodies and agent-owned
---tasks can call tools inline. Calls return a value and nil, or nil and an error string.
---Extension calls bypass agent tool lists and tool hooks. Sandbox rules apply.
---@type table<string, jig.ToolInfo|table<string, jig.ToolInfo>>
jig.tools = {}

jig.json = {}

---JSON `null` in an array or at the top level. It is truthy. Assign it to a field to encode the field as `null`.
---@type lightuserdata
jig.json.null = nil

---Encodes a Lua value as JSON. Empty tables encode as `{}` unless marked with `jig.json.array`.
---@param value any
---@return string
function jig.json.encode(value) end

---Parses a JSON string. A `null` field of an object reads as `nil`, and encoding the table writes the `null` back unless the field was assigned. `null` in an array or at the top level decodes to `jig.json.null`.
---@param text string
---@return any
function jig.json.decode(text) end

---Marks a table as an array, so that an empty one becomes `[]`. Without a table, makes a new one.
---@param table? table
---@return table
function jig.json.array(table) end

---Whether the value at `key` is a JSON `null`. A missing key returns `false`.
---@param table table
---@param key any
---@return boolean
function jig.json.isnull(table, key) end

---Text, images, and JSON values for models and UIs.
jig.content = {}

---@alias jig.Content string|number|boolean|table|jig.Media|jig.ContentSequence Text, a JSON value, an image, or a sequence of text and images.

---@class jig.Media An immutable image. It has no JSON form. Use `..` to join it with strings, images, and sequences.
---@operator concat(string|jig.Media|jig.ContentSequence): jig.ContentSequence
---@field kind "image"
---@field mime "image/png"|"image/jpeg"|"image/gif"|"image/webp" MIME type.
---@field size integer Size in bytes.
local Media = {}

---@class jig.ContentSequence An immutable list of text and images. It has no JSON form. Use `..` to create or extend one, and `jig.content.items` to read it.
---@operator concat(string|jig.Media|jig.ContentSequence): jig.ContentSequence

---Returns the image's bytes. Each call returns the same string without copying it.
---@return string
function Media:bytes() end

---Creates an image from the bytes of a PNG, JPEG, GIF, or WebP file. Raises an error for any other format.
---@param bytes string
---@return jig.Media
function jig.content.image(bytes) end

---@class jig.Presentation How UIs show a value. UIs derive each omitted field from the content.
---@field icon? string Icon name or raw SVG.
---@field summary? jig.Segment One-line summary.
---@field body? jig.Body Shown when the value is expanded.

---@class jig.Result A tool's result. Every field is optional.
---@field job? integer Job ID. Jig sets it at launch. Tools cannot set it.
---@field content? jig.Content Primary value. Omit it if there is none.
---@field details? any JSON value that is not shown and not sent to the model. `jig.json.null` is an explicit null.
---@field presentation? jig.Presentation|false How UIs show the result. `false` hides it.

---@class jig.ToolError : jig.Result The result of a failed tool. `tostring` returns text content as it is, any other JSON content as JSON, and a placeholder for each image. Use `..` to join it with strings and other tool errors into a string.
---@operator concat(string|jig.ToolError): string

---Iterates over the items of content. A string is one `"text"` item, an image is one `"image"` item, and any other JSON value, such as an array, is one `"json"` item. A sequence has an item for each text and image. `nil` has no items.
---@param content jig.Content?
---@return fun(): ("text"|"image"|"json")?, any
function jig.content.items(content) end

---Files and directories. Relative paths start at the directory where jig started. A function that fails returns `nil` and `"<path>: <reason>"`.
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

---@class jig.DateTable
---@field year integer Full four-digit year.
---@field month integer Month (1 to 12).
---@field day integer Day of month (1 to 31).
---@field hour integer Hour (0 to 23).
---@field min integer Minute (0 to 59).
---@field sec integer Second (0 to 60).
---@field wday integer Day of week (1 = Sunday to 7 = Saturday).
---@field yday integer Day of year (1 to 366).
---@field isdst boolean True when daylight saving time is active.

---Wall clock, monotonic clock, calendar formatting, and interruptible sleep.
jig.time = {}

---Current wall-clock time as fractional Unix seconds.
---@return number
function jig.time.now() end

---Monotonic clock in fractional seconds for measuring elapsed durations.
---@return number
function jig.time.monotonic() end

---Sleeps for `seconds`. Yields while waiting and returns `true` when the full
---duration elapsed, or `false` if interrupted.
---@param seconds number
---@return boolean
function jig.time.sleep(seconds) end

---Formats a Unix timestamp using a `strftime` format string or returns a calendar
---table for `"*t"` / `"!*t"`. Prefix `format` with `"!"` for UTC.
---Defaults to `"!%Y-%m-%dT%H:%M:%SZ"` and the current time.
---@param format? string
---@param timestamp? number
---@return string|jig.DateTable
function jig.time.date(format, timestamp) end

---Session-scoped key-value store of JSON values, persisted to the session directory.
---Shared by extensions, the root agent, and child agents within a session.
jig.store = {}

---Returns the decoded JSON value for `key`, or `nil` if absent.
---@param key string
---@return any
function jig.store.get(key) end

---Stores a JSON-serializable `value` under `key`. Passing `nil` deletes `key`.
---Raises if the value cannot be encoded as JSON, if `jig.lua.store_bytes` would be exceeded,
---or if the session's `store.json` cannot be read.
---@param key string
---@param value any
---@return boolean
function jig.store.set(key, value) end

---Removes `key`. Returns `true` if `key` existed, `false` otherwise.
---Raises if the session's `store.json` cannot be read.
---@param key string
---@return boolean
function jig.store.delete(key) end

---Returns stored keys in sorted order, optionally filtered by `prefix`.
---@param prefix? string
---@return string[]
function jig.store.keys(prefix) end

---Removes all entries from the session store. Deletes a `store.json` that cannot be read.
function jig.store.clear() end

---@class jig.ExecResult
---@field ok boolean True when the command exited with code 0 and did not time out.
---@field code integer The exit code, or -1 when a signal ended the command.
---@field signal? string The signal that ended the command, such as "SIGTERM".
---@field timed_out boolean
---@field stdout string
---@field stderr string

---@class jig.ExecOptions
---@field cwd? string
---@field env? table<string, string|false>
---@field clear_env? boolean
---@field stdin? string
---@field timeout? number
---@field stdout? false|fun(text: string) `false` discards the output. A function receives each chunk while the command runs. The result's field is empty.
---@field stderr? false|fun(text: string) As `stdout`.

---Runs the program `argv[1]` with the arguments in `argv` and waits for it to
---exit. Runs in its own process group. On timeout, the group receives SIGTERM,
---then SIGKILL 2 seconds later. Yields so other Lua code keeps running. Returns nil and an error if the command cannot start, is
---interrupted, or exceeds 64 MiB on a stream that no function receives. Raises
---any error from a stream callback after ending the command.
---@param argv string[]
---@param options? jig.ExecOptions
---@return jig.ExecResult?, string?
function jig.exec(argv, options) end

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

---@class jig.ModelMessage One message in a `jig.models.text` conversation.
---@field role "user"|"assistant"
---@field text string

---@class jig.ModelTextRequest Input table for `jig.models.text`.
---@field model string `"provider/name"` or unique model name. Pass `ctx.agent.model` (or `jig.agent.model` in `lua` scripts) to use the calling agent's model.
---@field system? string Optional system prompt.
---@field prompt? string Shorthand for a single user message. Mutually exclusive with `messages`.
---@field messages? jig.ModelMessage[] Non-empty conversation messages. Mutually exclusive with `prompt`.
---@field thinking? "off"|"low"|"medium"|"high"|"max" Thinking level (clamped to model support). Defaults to `"off"`.
---@field max_output? integer Maximum output tokens for this request.
---@field timeout? number Request timeout in seconds. Defaults to `60`.
---@field schema? table JSON Schema that the reply must match. Its `type` must be `"object"`. The call returns nil and an error string when the provider cannot enforce the schema or the reply is incomplete.

---@class jig.ReplyUsage Token counts for one `jig.models.text` reply.
---@field input integer Uncached prompt tokens.
---@field output integer Output tokens, including thinking tokens.
---@field cache_read integer Prompt tokens read from cache.
---@field cache_write integer Prompt tokens written to cache.

---@class jig.ModelTextReply Result of a `jig.models.text` call.
---@field text string Reply text. The JSON of `data` when the request has a `schema`.
---@field data? table The decoded reply. Set when the request has a `schema`.
---@field thinking string Reasoning trace, or `""` when absent.
---@field finish "stop"|"length"|"tool_calls"|"filtered"|"other" Why the reply ended.
---@field model string Resolved `"provider/name"` used for the request.
---@field usage jig.ReplyUsage Token usage of the request.

---@class jig.ModelCost Prices in USD per million tokens.
---@field input number
---@field output number
---@field cache_read number
---@field cache_write number

---@class jig.ModelTranscribeRequest Input table for `jig.models.transcribe`.
---@field data string Raw audio bytes (non-empty, up to 16 MiB).
---@field media_type string Audio MIME type (e.g. `"audio/wav"`, `"audio/webm"`, `"audio/mp4"`, `"audio/ogg"`, `"audio/mpeg"`, `"audio/flac"`).
---@field model string `"provider/name"` or unique transcription model name.
---@field language? string Optional ISO-639-1 language code hint (e.g. `"en"`).
---@field terms? string[] Optional vocabulary terms to boost during transcription.
---@field prompt? string Optional transcription prompt hint.
---@field timeout? number Request timeout in seconds. Defaults to `60`.

---@class jig.ModelTranscribeReply Result of a `jig.models.transcribe` call.
---@field text string Transcribed text.
---@field model string Resolved `"provider/name"` used for the request.

---@class jig.ModelQuestion A yes/no question, a choice when it has `options`, or a rating when it has `levels`.
---@field prompt string The question.
---@field options? table<string, string>|string[] The options to choose from: descriptions by name, or a list of names. At least 2.
---@field levels? string[] Descriptions of the levels of a rating, from the lowest to the highest. At least 2.
---@field yes? string When the answer to a yes/no question is yes.
---@field no? string When the answer to a yes/no question is no.

---@class jig.ModelClassifyRequest Input table for `jig.models.classify`.
---@field model string `"provider/name"` or unique classifier model name.
---@field input string|table The input that the questions are about.
---@field questions table<string, jig.ModelQuestion> Questions by name.
---@field timeout? number Request timeout in seconds. Defaults to `60`.

---@class jig.ModelAnswer
---@field probability? number The probability of yes. Only for a yes/no question.
---@field choice? string The most probable option. Only for a choice.
---@field score? number The average level, weighted by probability. The lowest level is 1. Only for a rating.
---@field probabilities? table<string, number>|number[] The probability of each option by name, or of each level in order.
---@field confidence? number The provider's confidence in the answer, from 0 to 1. Not set for a yes/no question.

---@class jig.ModelClassifyReply Result of a `jig.models.classify` call.
---@field answers table<string, jig.ModelAnswer> Answers by question name.
---@field model string Resolved `"provider/name"` used for the request.
---@field usage jig.ReplyUsage

---@class jig.ModelInfo Read-only metadata for one available model.
---@field name string Short model name.
---@field provider string Provider name.
---@field full_name string Full `provider/name`.
---@field kind "chat"|"transcription"|"classifier" Capability category of the model.
---@field context_window integer Context window size in tokens (0 when unknown).
---@field max_output integer Maximum output tokens per reply.
---@field images boolean Whether the model accepts images.
---@field default boolean True for the active voice-prompt transcription model.
---@field thinking string[] Supported thinking levels.
---@field cost? jig.ModelCost Pricing per million tokens, when known.

---One-shot model calls and model catalog inspection.
jig.models = {}

---Where Jig finds metadata for models that their providers do not describe. Jig fills
---missing `cost`, `context_window`, `max_output`, `images`, `levels`, and `cache_ttl`
---from it, and leaves every value that the provider or `init.lua` sets. Default:
---`{ url = "https://models.dev/api.json" }`. Set to `nil` to disable.
---@type jig.Catalog?
jig.models.catalog = { url = "https://models.dev/api.json" }

---Voice-prompt transcription settings. Initialized to a table so global and
---per-project configs can append to `jig.transcription.terms`.
jig.transcription = {}

---Default voice-prompt model (`"provider/name"` or unique model name), `false` to
---disable voice prompts, or `nil` (default) for automatic selection.
---@type string|false|nil
jig.transcription.model = nil

---Optional default ISO-639-1 language hint for voice prompts (e.g. `"en"`).
---@type string?
jig.transcription.language = nil

---Domain or project vocabulary terms passed to the transcription provider.
---@type string[]
jig.transcription.terms = {}

---Optional free-text hint for prompt-capable transcription models.
---@type string?
jig.transcription.prompt = nil

---Runs a one-shot text completion without tools, agent history, or hooks.
---Yields while waiting so other Lua hooks and tasks keep running.
---Usage counts toward the calling agent's usage without changing its context window.
---Raises on invalid arguments; returns `nil, err` on runtime or provider errors.
---@param req jig.ModelTextRequest
---@return jig.ModelTextReply?, string?
function jig.models.text(req) end

---Transcribes audio bytes with a configured transcription model.
---Yields while waiting so other Lua hooks and tasks keep running.
---Raises on invalid arguments; returns `nil, err` on runtime or provider errors.
---@param req jig.ModelTranscribeRequest
---@return jig.ModelTranscribeReply?, string?
function jig.models.transcribe(req) end

---Answers questions about an input with a classifier model, which returns probabilities
---instead of text. Yields while waiting so other Lua hooks and tasks keep running.
---Usage counts toward the calling agent's usage without changing its context window.
---Raises on invalid arguments; returns `nil, err` on runtime or provider errors.
---@param req jig.ModelClassifyRequest
---@return jig.ModelClassifyReply?, string?
function jig.models.classify(req) end

---Returns read-only metadata for all available models.
---@return jig.ModelInfo[]
function jig.models.list() end

---@class jig.Task Handle to a concurrent task started with `ctx.async.start` or `jig.async.start`.
---Implements `__close`: cancels the task and joins it when yieldable.
---@field wait fun(self: jig.Task): boolean, ... Yields until the task completes and returns `true, ...` or `false, err`.
---@field cancel fun(self: jig.Task) Cancels the task without yielding. In a `lua` script, also cancels the tasks that it started.
---@field done fun(self: jig.Task): boolean Returns whether the task has reached its terminal state.

---The `ctx.async` functions.
---@class jig.Async
---@field start fun(fn: fun(ctx: jig.Context): ...): jig.Task Starts `fn` as a task that continues after the current callback returns. `fn` runs once the callback yields or returns, with a new context for the same agent. The task belongs to that agent, or to the loaded configuration when the context has no agent. An interrupt does not cancel it. Stopping the agent, reloading the configuration, and stopping the core cancel it.
---@field waitany fun(...: jig.Task): jig.Task Yields until any of the given tasks finishes and returns that task.
---@field all fun(...: fun(): any): table, table Runs all functions concurrently and returns `results, errors` tables indexed by argument position. The functions are canceled with the current callback.
---@field race fun(...: fun(): ...): integer, boolean, ... Runs all functions concurrently, cancels and joins all losers once the first finishes, and returns `winner_index, ok, ...`.
---@field timeout fun(seconds: number, fn: fun(): ...): boolean, ... Returns `ok, ...` if `fn` finishes within `seconds`, or `false, "timeout"` after canceling and joining `fn`.

---Structured concurrency primitives scoped to the active script. Available only
---in scripts of the `lua` tool. Extensions use `ctx.async`.
jig.async = {}

---Starts `fn` as a child task owned by the current script. Unfinished tasks are
---canceled and joined automatically when the script exits.
---@param fn fun(): ...
---@return jig.Task
function jig.async.start(fn) end

---Yields until any of the given tasks finishes and returns that task.
---@param ... jig.Task
---@return jig.Task
function jig.async.waitany(...) end

---Runs all functions concurrently and returns `results, errors` tables indexed
---by argument position.
---@param ... fun(): any
---@return table, table
function jig.async.all(...) end

---Runs all functions concurrently, cancels and joins all losers once the first
---finishes, and returns `winner_index, ok, ...`.
---@param ... fun(): ...
---@return integer, boolean, ...
function jig.async.race(...) end

---Races `fn` against a `seconds` timer. Returns `ok, ...` if `fn` finishes
---first, or `false, "timeout"` after canceling and joining `fn`.
---@param seconds number
---@param fn fun(): ...
---@return boolean, ...
function jig.async.timeout(seconds, fn) end
