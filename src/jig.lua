---@meta
-- The `jig` table that init.lua uses. `zig build` installs this file as
-- share/jig/types/jig.lua below the prefix; add that directory to the
-- `workspace.library` of the Lua language server.

---@class jig
jig = {}

---@class jig.ToolContext
---@field previous? { execute: fun(args: table): string } The tool that this one took the place of. `execute` raises an error when that tool fails.

---@class jig.Tool
---@field name string A tool with the name of an earlier one takes its place.
---@field description? string What the model reads about the tool.
---@field prompt? string Guidelines for the model, in Markdown, that the system prompt holds while the tool is registered.
---@field parameters? table The JSON schema of the arguments.
---@field execute fun(args: table, ctx: jig.ToolContext): string? Returns the text for the model. An error becomes a failed result.
---@field render_call? fun(args: table, ctx: { cwd: string }): string How a UI shows the arguments of a call, after the name of the tool. `ctx.cwd` is the working directory of the session.
---@field render_result? fun(text: string): string, string? A short summary that a UI shows beside the call, and what it shows once the call is open (the text, when not given).

---Adds a tool that the model can call.
---@param tool jig.Tool
function jig.tool(tool) end

---@class jig.ToolCall
---@field id string
---@field name string
---@field args_json string

---@class jig.Message
---@field role "user"|"assistant"|"tool_result"|"event"
---@field text string
---@field thinking? string Only for an assistant.
---@field tool_calls? jig.ToolCall[] Only for an assistant.
---@field call_id? string Only for a tool result.
---@field source? string Only for an event: what raised it.

---@class jig.Prompt
---@field system string
---@field messages jig.Message[]

---@class jig.Call
---@field name string
---@field args? table

---@class jig.Result
---@field text string
---@field is_error boolean

---Adds a hook. Hooks run in the order they were added.
---
---`before_request` can return a table with a new `system` or new `messages` for one request. The conversation does not change.
---`tool_call` can return a reason, and then the call does not run.
---`tool_result` can return a new text, or a table with `text` and `is_error`.
---`run_end` runs when a prompt ended.
---@overload fun(event: "before_request", hook: fun(prompt: jig.Prompt): { system?: string, messages?: jig.Message[] }?)
---@overload fun(event: "tool_call", hook: fun(call: jig.Call): string?)
---@overload fun(event: "tool_result", hook: fun(call: jig.Call, result: jig.Result): (string|{ text?: string, is_error?: boolean })?)
---@overload fun(event: "run_end", hook: fun())
---@param event "before_request"|"tool_call"|"tool_result"|"run_end"
---@param hook function
function jig.on(event, hook) end

---Adds a section to the system prompt, after the guidelines of the tools.
---Sections keep the order of the calls.
---@param text string Markdown.
function jig.prompt(text) end

---Adds a name of context files, such as "AGENTS.user.md". Jig reads each name,
---after AGENTS.md, in the config directory and in every directory from the
---root down to the working directory, and puts the files in the system prompt.
---@param name string
function jig.context_file(name) end

---Adds a place of skills: a directory of skill directories, each with a
---SKILL.md. "~/" starts at the home directory, and a relative path at the
---working directory. It ranks below the project's .agents/skills and above
---the places of jig, in the order of the calls.
---@param path string
function jig.skill_path(path) end

---Shows one line to the user.
---@param text string
---@param level? "info"|"error" The default is "info".
function jig.notify(text, level) end

---@class jig.Levels What the provider calls each reasoning level. A level that is left out is not supported.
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

---@class jig.Model
---@field name string The short name that `--model` takes.
---@field id string The name the provider knows the model by.
---@field levels? jig.Levels
---@field context_window? integer In tokens.
---@field max_output? integer The most tokens one reply may hold.
---@field cost? jig.Cost

---@class jig.Provider
---@field name string A provider with the name of an earlier one changes the fields that it gives.
---@field shape? "chat_completions"
---@field url? string `${NAME}` stands for the environment variable NAME.
---@field token? string `${NAME}` stands for the environment variable NAME.
---@field session_header? string The header that carries the id of the session.
---@field headers? table<string, string> `${NAME}` in a value stands for the environment variable NAME.
---@field models? jig.Model[]

---Adds a provider, or changes one.
---@param provider jig.Provider
function jig.provider(provider) end

---@class jig.ProviderModel: jig.Model
---@field provider string The name of the provider that serves the model.

---Adds a model to a provider. A model with the name of an earlier one takes its place.
---@param model jig.ProviderModel
function jig.model(model) end

---Sets what a new session starts with.
---@param defaults { model?: string, thinking?: "off"|"low"|"medium"|"high"|"max" }
function jig.defaults(defaults) end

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
---@field env? { allow?: string[] } With the sandbox on, the names of the only variables that commands get, with `*`, besides PATH, HOME, TMPDIR and the locale (LANG and the POSIX LC_ variables), which they always get. Each call adds to the list.

---Turns the sandbox on, and adds to what the agent may touch. Without a call
---there is no sandbox. With one and no rule, a read is allowed and a write
---is not, except to /dev/null. A write deny also stops a rename of each
---directory above it.
---@param policy jig.Sandbox
function jig.sandbox(policy) end

---@class jig.Paths Where jig keeps things. A place that jig cannot find is nil.
---@field config? string The config directory, with init.lua.
---@field sessions? string The directory of the session files.
---@field program? string The jig program.

---The places of jig, for sandbox rules that keep the agent out of them.
---@type jig.Paths
jig.paths = {}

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
