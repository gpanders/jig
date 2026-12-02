//! The protocol between the core and its clients: requests from any client,
//! and responses and messages from the core.

const std = @import("std");

const models = @import("models.zig");
const tools = @import("tools.zig");
const provider = @import("provider.zig");
const dialogs = @import("ui/dialog.zig");
const actions = @import("ui/actions.zig");
pub const ui_content = @import("ui/content.zig");

/// Picked by the client. The response to a request carries the same id.
pub const RequestId = u32;

/// The version of this protocol. A core and a client must have the same one.
pub const version: u32 = 1;

/// A JSON value, held as its text. Empty text means no value. The wire
/// carries the value itself, not a string that holds it.
pub const Json = struct {
    text: []const u8 = "",

    pub fn jsonStringify(self: Json, json: *std.json.Stringify) std.Io.Writer.Error!void {
        if (self.text.len == 0) return json.write(null);
        try json.beginWriteRaw();
        try json.writer.writeAll(self.text);
        json.endWriteRaw();
    }

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!Json {
        const value = try std.json.innerParse(std.json.Value, arena, source, options);
        return jsonParseFromValue(arena, value, options) catch error.OutOfMemory;
    }

    pub fn jsonParseFromValue(
        arena: std.mem.Allocator,
        value: std.json.Value,
        _: std.json.ParseOptions,
    ) std.json.ParseFromValueError!Json {
        if (value == .null) return .{};
        return .{ .text = try std.json.Stringify.valueAlloc(arena, value, .{}) };
    }
};

/// How many requests the core holds before it reads them. A client keeps at most
/// `inbox_capacity - 1` requests without a response, so a request is never
/// refused for room and `detach` always fits.
pub const inbox_capacity = 16;

pub const Notice = struct {
    kind: Kind,
    text: []const u8,

    pub const Kind = enum { err, warning, info };
};

/// Conversation history was compacted.
pub const Compaction = struct {
    tokens_before: u64,
    tokens_after: u64,
    elapsed_ms: ?u64 = null,
};

pub const Block = ui_content.Block;
pub const Content = ui_content.Content;
pub const Part = ui_content.Part;
pub const Body = ui_content.Body;
pub const Bundle = ui_content.Bundle;
pub const Usage = provider.Usage;
pub const Used = models.Used;

/// Usage for one provider request, cumulative session totals and what they
/// cost. Sent after each request and when a price changes.
pub const UsageReport = struct {
    /// The model of the request, as `provider/name`.
    model: []const u8,
    request: Usage,
    /// By model, also those of subagents.
    session: Used,
    /// The cost of `session` at the current prices.
    cost: models.Spent = .{},
    /// In USD, by model. A model without a price is not in it.
    costs: std.json.ArrayHashMap(f64) = .{},
    /// How many tokens the conversation holds after this request.
    context_tokens: u64,
    /// How many tokens the model can hold. Zero when unknown.
    context_window: u32,
};

/// Current core activity, such as "Working" during a run.
pub const Activity = struct {
    text: []const u8,
    /// In percent, when it is known.
    progress: ?u8 = null,
};

/// Current core status, sent on change and after the `attach` response.
pub const Status = struct {
    /// The run of the root session. Null while the core is idle.
    run: ?Run = null,
    /// What the core does now. Null when it does nothing to show.
    activity: ?Activity = null,
    /// Why the run waits for the user. Null when it does not wait.
    blocked: ?Reason = null,
    /// Active retry state for the root session. Null when not retrying.
    retry: ?Retry = null,

    pub const Run = struct {
        /// When the run started, in Unix milliseconds.
        started_ms: i64,
    };

    pub const Retry = struct {
        /// 1-based attempt number.
        attempt: u8,
        /// Maximum number of retries before failing.
        max_attempts: u8,
        /// When the next attempt starts, in Unix milliseconds. Null when the
        /// wait has ended and the retry request is in flight.
        next_attempt_ms: ?i64 = null,
        /// Short description of the failure that triggered this retry.
        reason: []const u8,
        /// Whether this retry is for a compaction summary request.
        compaction: bool = false,

        pub fn deinit(self: Retry, gpa: std.mem.Allocator) void {
            gpa.free(self.reason);
        }
    };

    pub const Reason = enum {
        permission,
        question,
        auth,
    };

    pub fn deinit(self: Status, gpa: std.mem.Allocator) void {
        if (self.activity) |activity| gpa.free(activity.text);
        if (self.retry) |retry| retry.deinit(gpa);
    }
};

pub const Level = models.Level;
pub const Action = tools.Action;
pub const Dialog = dialogs.Dialog;
/// An action of the core that can run now.
pub const Available = actions.Available;
pub const UiAction = actions.UiAction;

/// The model that answers an agent's next request.
pub const Selection = struct {
    /// The id of the agent.
    agent: []const u8,
    model: []const u8,
    /// How much the model reasons. Null for a model without reasoning.
    level: ?Level,
};

/// Decision for a sandboxed command check: allow with profile or deny.
pub const Checked = struct {
    verdict: Verdict,
    /// The real program.
    path: []const u8 = "",
    /// The Seatbelt profile that the command runs under.
    profile: []const u8 = "",
    /// Why the command does not run.
    reason: []const u8 = "",
    /// `NAME=value`: the variables that the command gets besides the caller's.
    env: []const []const u8 = &.{},

    pub const Verdict = enum { allow, deny };

    pub fn deinit(self: Checked, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
        gpa.free(self.profile);
        gpa.free(self.reason);
        for (self.env) |pair| gpa.free(pair);
        gpa.free(self.env);
    }
};

pub const Session = struct {
    /// The session id, which is the root agent's id. A recorded session's
    /// file has this name.
    id: []const u8 = "",
    /// `provider/name`. Empty until a model can be used; a `selection`
    /// arrives when one is.
    model: []const u8,
    /// How much the model reasons. Null for a model without reasoning.
    level: ?Level = null,
    cwd: []const u8,
    /// The models that can be selected, in order.
    models: []const Choice = &.{},
    /// The values that extensions published, by name. Empty when there
    /// are none.
    vars: Json = .{},

    pub const Choice = struct {
        /// `provider/name`.
        name: []const u8,
        /// The levels that it supports, in order. Empty for a model
        /// without reasoning.
        levels: []const Level = &.{},
        /// Its prices. Null when they are unknown.
        cost: ?models.Cost = null,
    };

    pub fn deinit(self: Session, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.model);
        gpa.free(self.cwd);
        gpa.free(self.vars.text);
        for (self.models) |choice| {
            gpa.free(choice.name);
            gpa.free(choice.levels);
        }
        gpa.free(self.models);
    }
};

/// An agent in the tree (the root or a subagent).
pub const Agent = struct {
    /// `<session id>/<number>`. A bare session id names the session's root,
    /// as does `<session id>/0`.
    id: []const u8,
    /// The id of the agent that started it. Empty for the root.
    parent: []const u8,
    /// The call that started it. A call's `parent` names it. Empty for the root.
    call: []const u8,
    /// The name of its definition.
    name: []const u8,
    /// Its title, for the user.
    title: []const u8,

    pub fn deinit(self: Agent, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.parent);
        gpa.free(self.call);
        gpa.free(self.name);
        gpa.free(self.title);
    }
};

/// A background job managed by the core (a backgrounded tool call or subagent).
pub const Job = struct {
    /// `<session id>/<number>`. Matches the agent's id for a subagent job.
    id: []const u8,
    /// Id of the agent that started this job.
    agent: []const u8,
    /// Tool call id that started this job.
    call: []const u8 = "",
    /// Tool name that started this job.
    tool: []const u8,
    /// Short one-line description for display.
    summary: []const u8 = "",
    /// Unix milliseconds when the job started.
    started_ms: i64,
    /// Terminal state, or null while running.
    status: ?Job.Status = null,
    /// Exit code or signal number when `status` is `.exited` or `.signal`.
    code: ?u32 = null,
    /// Rendered final result body once ended.
    result: Body = &.{},
    /// Unix milliseconds when the job ended, or null while running.
    ended_ms: ?i64 = null,

    pub const Status = enum { completed, failed, stopped, exited, signal };

    pub fn deinit(self: Job, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.agent);
        gpa.free(self.call);
        gpa.free(self.tool);
        gpa.free(self.summary);
        ui_content.deinitBody(gpa, self.result);
    }
};

/// The response to `attach`: the state of the session when the UI
/// attached. The messages after it change that state.
pub const Attached = struct {
    session: Session,
    /// The options of the UI, after the `ui_attach` hooks. Empty when the
    /// UI sent none.
    options: Json = .{},
    status: Status = .{},
    /// The open dialogs, oldest first.
    dialogs: []const Dialog = &.{},
    /// The agents in the tree, the root first and each subagent after the
    /// agent that started it.
    agents: []const Agent = &.{},
    /// Background jobs currently in the job table (running and ended), oldest first.
    jobs: []const Job = &.{},
    actions: []const Available = &.{},
    /// Null before the first request of the session.
    usage: ?UsageReport = null,
    /// The prompts that wait for the next request, oldest first.
    queue: []const []const u8 = &.{},

    pub fn deinit(self: Attached, gpa: std.mem.Allocator) void {
        self.session.deinit(gpa);
        gpa.free(self.options.text);
        self.status.deinit(gpa);
        for (self.dialogs) |dialog| dialog.deinit(gpa);
        gpa.free(self.dialogs);
        for (self.agents) |agent| agent.deinit(gpa);
        gpa.free(self.agents);
        for (self.jobs) |job| job.deinit(gpa);
        gpa.free(self.jobs);
        actions.freeList(gpa, self.actions);
        if (self.usage) |usage| (Message{ .usage = usage }).deinit(gpa);
        for (self.queue) |prompt| gpa.free(prompt);
        gpa.free(self.queue);
    }
};

/// Response to a single request: result or error. The core answers each
/// request once in arrival order; clients match responses by `id`.
pub const Response = struct {
    id: RequestId,
    outcome: Outcome,

    pub const Outcome = union(enum) {
        result: Result,
        err: Error,
    };

    /// Per-method result payload. Void variants confirm completion (for
    /// `submit`, that the prompt is queued behind earlier prompts).
    pub const Result = union(std.meta.Tag(Request.Method)) {
        attach: Attached,
        detach,
        subscribe,
        unsubscribe,
        submit,
        interrupt,
        set_model,
        set_thinking,
        set_title,
        run_action,
        stop_job,
        dialog_reply,
        change_dir,
        /// Verdict and optional profile for a shimmed command.
        sandbox_run: Checked,
        /// The new core takes the place of this one next.
        restart,
        /// The core's session identity, preview, and current run/dialog status.
        status: SessionInfo,
        /// The core ends after it.
        stop,

        /// The result of a method that returns nothing.
        pub fn done(method: std.meta.Tag(Request.Method)) Result {
            switch (method) {
                inline else => |tag| {
                    if (@FieldType(Result, @tagName(tag)) != void) unreachable;
                    return @unionInit(Result, @tagName(tag), {});
                },
            }
        }
    };

    pub const Error = struct {
        code: Code,
        /// For a person. Can be empty.
        message: []const u8 = "",

        pub const Code = enum {
            /// To `attach`: this connection is already attached.
            already_attached,
            /// To `attach`: the client has another protocol version than the core.
            incompatible,
            /// To `attach`: the client detached before the attach was done.
            detached,
            /// To `run_action`, `dialog_reply`, `restart` and `stop`: the
            /// sender is not attached.
            not_attached,
            /// To `submit`: the core had no room for the prompt.
            refused,
            /// To `set_model`: no model with this name can be selected.
            unknown_model,
            /// To `submit` and `set_thinking`: no model can be used yet.
            no_model,
            /// To `restart`: the core cannot restart now, or the UI sent
            /// more before the response. To another method: the core
            /// cannot take it now.
            busy,
            /// To `restart`: this core cannot restart.
            restart_failed,
            /// To `run_action`: no action has this name, or it cannot run
            /// now. To `dialog_reply`: the dialog is not open.
            unknown_action,
            /// To `subscribe`, `submit`, `run_action`, `set_model`,
            /// `set_thinking` and `set_title`: no agent of the session has
            /// this id. To `submit` and `run_action`: the agent is not the
            /// root agent.
            unknown_agent,
            /// To `stop_job`: no job of this session has this id.
            unknown_job,
            /// The method is not offered here.
            unsupported,
            /// The params do not fit the method. To `change_dir`: the path
            /// is not a directory.
            invalid,
            /// The client could not read the result. The core never sends it.
            unreadable,
        };
    };

    pub fn deinit(self: Response, gpa: std.mem.Allocator) void {
        switch (self.outcome) {
            .result => |result| switch (result) {
                .attach => |attached| attached.deinit(gpa),
                .sandbox_run => |checked| checked.deinit(gpa),
                .status => |info| info.deinit(gpa),
                else => {},
            },
            .err => |err| gpa.free(err.message),
        }
    }
};

/// Lightweight summary of a live core's session and activity, returned by `status`.
pub const SessionInfo = struct {
    id: []const u8 = "",
    cwd: []const u8 = "",
    title: []const u8 = "",
    preview: []const u8 = "",
    status: Status = .{},

    pub fn deinit(self: SessionInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.cwd);
        gpa.free(self.title);
        gpa.free(self.preview);
        self.status.deinit(gpa);
    }
};

/// A user's prompt and the time it was recorded.
pub const Prompt = struct {
    text: []const u8,
    /// Unix milliseconds.
    time: i64,
};

/// A message that the core sends without a request.
pub const Message = union(enum) {
    response: Response,
    /// Begins the replay of a subscribed agent's transcript: the earlier
    /// conversation and any active run. Sent after the response to
    /// `subscribe` and after a resync.
    replay_start,
    replay_end,
    /// The core stopped sending the transcript of the agent with this id,
    /// because the agent ended or the session changed.
    subscription_end: []const u8,
    /// Sent when the client fell behind and messages were dropped. Followed by
    /// full core state and a replay of the subscribed transcript. A client clears
    /// what it shows on receipt.
    resync,
    /// User prompt replayed from the session, or a prompt that a hook
    /// added. `time` is when the session recorded it, in Unix
    /// milliseconds.
    user_message: Prompt,
    /// A prompt joined the end of the queue. Sent when it does and in a
    /// replay, in queue order.
    queued_prompt: []const u8,
    /// A reply starts. Comes before its first text, thinking or call.
    /// `time` is when the session recorded the reply, in Unix
    /// milliseconds.
    reply_start: struct { time: i64 },
    text_delta: []const u8,
    thinking_delta: []const u8,
    /// Discards trailing streamed bytes from a failed attempt that is about
    /// to be retried.
    stream_discard: struct { text: u64, thinking: u64 },
    /// Tool call initiated by the model, with rendered display arguments.
    tool_call: struct {
        id: []const u8,
        /// The call that started the subagent that made this call. Null
        /// for a call of the root session.
        parent: ?[]const u8 = null,
        name: []const u8,
        /// One short line after the name of the tool.
        summary: Block,
        /// Expanded call view as MIME-bundled parts. If empty, the open call displays `summary`.
        body: Body = &.{},
    },
    /// A call started to run. `started_ms` is the wall-clock time, in
    /// Unix milliseconds. `actions` are the actions of the call, named
    /// `tool.action`. A replay holds one for each running call.
    tool_start: struct { call_id: []const u8, started_ms: i64, actions: []const Action },
    /// Text that a running call printed, which follows the text of the
    /// earlier `tool_output` of the call. It ends at the end of a line.
    /// A client can drop it, since `tool_result` takes its place. A replay
    /// holds the end of the output of each running call in one message.
    tool_output: struct { call_id: []const u8, text: []const u8 },
    /// Completed tool call. `summary` is the collapsed one-line label;
    /// `body` holds the MIME-bundled parts shown when open. `time` is when the
    /// session recorded the result, in Unix milliseconds. `elapsed_ms` is the
    /// call duration in milliseconds when recorded.
    tool_result: struct {
        call_id: []const u8,
        is_error: bool,
        summary: Block,
        body: Body = &.{},
        time: i64,
        elapsed_ms: ?u64 = null,
    },
    notice: Notice,
    /// Conversation history was compacted.
    compaction: Compaction,
    /// Something happened outside the conversation. The model gets it as an event, not as a prompt.
    /// `body` holds optional MIME-bundled parts for rich rendering in UIs.
    event: struct { source: []const u8, text: []const u8, body: Body = &.{} },
    /// The root agent's working directory changed, after `change_dir` or the
    /// root agent's `cd` tool call.
    session: struct { id: []const u8, cwd: []const u8 },
    /// The model or the reasoning level changed. Requests that already
    /// run keep the selection they started with. Arrives before the
    /// response to the request that changed it.
    selection: Selection,
    /// The models that can be selected changed. They take the place of
    /// the `models` of the session.
    models: []const Session.Choice,
    /// Token usage from a completed provider request (including failed or
    /// interrupted requests).
    usage: UsageReport,
    /// The actions of the core that can run now, which take the place of
    /// the ones before. Sent after the response to `attach` and when they
    /// change.
    actions: []const Available,
    /// A semantic dialog opens and requests one reply from the user. Sent
    /// again for each open dialog after the response to `attach`. A UI
    /// ignores an id that is already open.
    dialog_open: Dialog,
    /// A dialog ended: it was answered, cancelled or closed. Sent to every
    /// UI. A UI ignores an id that is not open.
    dialog_close: u32,
    /// An agent joined the tree. Sent to every UI.
    agent_start: Agent,
    /// An agent's metadata (such as its title) changed. Sent to every UI.
    agent_update: Agent,
    /// The agent with this id left the tree. Sent to every UI. A UI
    /// ignores an id that it does not know.
    agent_end: []const u8,
    /// A background job started (or was re-activated). Sent to every UI.
    job_start: Job,
    /// A background job ended. Sent to every UI.
    job_end: struct {
        id: []const u8,
        status: Job.Status,
        code: ?u32 = null,
        result: Body = &.{},
        ended_ms: i64,
    },
    /// A background job was removed from the job table (closed or reaped).
    job_remove: []const u8,
    /// Streamed output chunk from a running background job. Sent to subscribers
    /// of the agent that started the job.
    job_output: struct {
        id: []const u8,
        call: []const u8 = "",
        text: []const u8,
    },
    /// Values that extensions published, by name, which take the place of
    /// the ones before. A null value removes one. Values not named stay.
    vars: Json,
    /// Current core status. Sent when it changes and after the `attach`
    /// response, before a replay. A run starts before its `prompt_start`.
    status: Status,
    /// The first queued prompt started running. `time` is when the
    /// session recorded it, in Unix milliseconds.
    prompt_start: Prompt,
    /// An interrupt took the first `count` queued prompts off the queue. `text`
    /// joins them in queue order with blank lines. A `count` of 0 after an
    /// attach returns the prompts of an interrupt while no UI was attached.
    prompts_returned: struct { count: usize, text: []const u8 },

    pub fn deinit(self: Message, gpa: std.mem.Allocator) void {
        switch (self) {
            .response => |response| response.deinit(gpa),
            .user_message, .prompt_start => |prompt| gpa.free(prompt.text),
            .queued_prompt, .subscription_end, .agent_end, .job_remove => |text| gpa.free(text),
            .reply_start => {},
            .agent_start, .agent_update => |agent| agent.deinit(gpa),
            .job_start => |job| job.deinit(gpa),
            .job_end => |ended| {
                gpa.free(ended.id);
                ui_content.deinitBody(gpa, ended.result);
            },
            .job_output => |output| {
                gpa.free(output.id);
                gpa.free(output.call);
                gpa.free(output.text);
            },
            .session => |info| {
                gpa.free(info.id);
                gpa.free(info.cwd);
            },
            .text_delta => |text| gpa.free(text),
            .thinking_delta => |text| gpa.free(text),
            .tool_call => |call| {
                gpa.free(call.id);
                if (call.parent) |parent| gpa.free(parent);
                gpa.free(call.name);
                call.summary.deinit(gpa);
                ui_content.deinitBody(gpa, call.body);
            },
            .tool_start => |start| {
                gpa.free(start.call_id);
                for (start.actions) |action| {
                    gpa.free(action.name);
                    gpa.free(action.label);
                }
                gpa.free(start.actions);
            },
            .tool_output => |output| {
                gpa.free(output.call_id);
                gpa.free(output.text);
            },
            .tool_result => |result| {
                gpa.free(result.call_id);
                result.summary.deinit(gpa);
                ui_content.deinitBody(gpa, result.body);
            },
            .notice => |notice| gpa.free(notice.text),
            .event => |event| {
                gpa.free(event.source);
                gpa.free(event.text);
                ui_content.deinitBody(gpa, event.body);
            },
            .selection => |selection| {
                gpa.free(selection.agent);
                gpa.free(selection.model);
            },
            .models => |list| {
                for (list) |choice| {
                    gpa.free(choice.name);
                    gpa.free(choice.levels);
                }
                gpa.free(list);
            },
            .vars => |vars| gpa.free(vars.text),
            .status => |status| status.deinit(gpa),
            .dialog_open => |dialog| dialog.deinit(gpa),
            .dialog_close => {},
            .actions => |available| actions.freeList(gpa, available),
            .prompts_returned => |returned| gpa.free(returned.text),
            .usage => |report| {
                gpa.free(report.model);
                var session = report.session;
                models.freeUsed(gpa, &session);
                var costs = report.costs;
                for (costs.map.keys()) |name| gpa.free(name);
                costs.map.deinit(gpa);
            },
            .replay_start, .replay_end, .resync, .stream_discard, .compaction => {},
        }
    }
};

/// A command that is about to run through its shim.
pub const SandboxRun = struct {
    command: []const u8,
    /// The arguments after the name.
    args: []const []const u8 = &.{},
    /// Where it runs.
    cwd: []const u8 = "",
    /// The tool call that started it, for the tag of its denials.
    call: u64 = 0,
};

/// A request from any client to the core.
pub const Request = struct {
    id: RequestId,
    method: Method,

    pub const Method = union(enum) {
        /// Tells the core that a UI is present. An attached UI gets dialogs and
        /// option updates. It gets an agent's transcript only while it
        /// subscribes to that agent.
        /// `version` is the sender's protocol version. `name` names the UI.
        /// `options` holds the UI's default options, modified by
        /// `ui_attach` hooks. `actions` lists UI-handled actions and their
        /// default keys, bound as `name:action`. `accept` lists MIME types
        /// the UI understands in tool bodies (`text/plain` is always included).
        /// The request owns its strings and slices.
        attach: struct {
            version: u32 = version,
            name: []const u8 = "",
            options: Json = .{},
            actions: []const UiAction = &.{},
            accept: []const []const u8 = &.{},
            option_maps: []const []const u8 = &.{},
        },
        /// When the sender is attached, the response is the last message
        /// the core sends to it.
        detach,
        /// The core sends the agent with this id to the sender: the
        /// session's status, usage, queue, selection and agents, a replay
        /// of the agent's transcript, then its live messages. An attached
        /// UI has the session's state already and gets the replay first.
        /// An agent that ended gets its replay, then `subscription_end`.
        /// Each sender follows one agent, so a new subscription ends the
        /// one before. The sender does not have to attach. An agent's id is
        /// `<session id>/<n>`. The root agent's is `<session id>/0`, or the
        /// session id alone.
        subscribe: []const u8,
        /// The core stops sending the transcript of the agent with this id.
        unsubscribe: []const u8,
        /// The user submitted a prompt to the agent with this id. Only the
        /// root agent takes prompts. When `interrupt` is true and the agent is
        /// busy, interrupts the current turn without a notice and sends the
        /// prompt immediately in the same run.
        submit: struct { agent: []const u8, text: []const u8, interrupt: bool = false },
        /// Ends the run of the agent with this id. The root agent's id is
        /// the session's id. The agents that it started keep running. Its
        /// queued prompts come back.
        interrupt: []const u8,
        /// Selects the model with this name for the agent with this id.
        /// The name is `provider/name`, or the name alone when one provider
        /// has it. The level is the one nearest to the level the user asked
        /// for.
        set_model: struct { agent: []const u8, model: []const u8 },
        /// Requested reasoning level for the agent with this id. Clamped to
        /// the nearest supported level and remembered across model
        /// switches.
        set_thinking: struct { agent: []const u8, level: Level },
        /// Sets the title of the agent with this id. An empty title clears it.
        set_title: struct { agent: []const u8, title: []const u8 },
        /// Runs a named core, tool, or extension action with optional
        /// arguments for the agent with this id. Only the root agent runs
        /// actions.
        run_action: struct { agent: []const u8, name: []const u8, args: Json = .{} },
        /// Stops the running background job with this `<session>/<n>` id.
        stop_job: struct { id: []const u8 },
        /// The user answered or cancelled an open dialog.
        dialog_reply: dialogs.Reply,
        /// Moves the root agent to this directory while it does not run. A
        /// relative path starts at the root agent's working directory.
        change_dir: []const u8,
        /// Shim authorization request for a sandboxed command. May block
        /// waiting for user confirmation.
        sandbox_run: SandboxRun,
        /// Replaces the core process with the binary on disk while keeping
        /// the session. Any attached UI may send it. The UI sends no
        /// further requests until the response, detaches on success, then
        /// re-attaches on the same connection. The next attach response
        /// comes from the new core (or the old core with a notice on
        /// failure).
        restart,
        /// Queries the core's session id, cwd, preview, and status without
        /// attaching or subscribing.
        status,
        /// Interrupts the session and ends the core for every client. Any
        /// attached UI may send it.
        stop,
    };

    pub fn deinit(self: Request, gpa: std.mem.Allocator) void {
        switch (self.method) {
            .set_model => |selected| {
                gpa.free(selected.agent);
                gpa.free(selected.model);
            },
            .set_thinking => |selected| gpa.free(selected.agent),
            .set_title => |rename| {
                gpa.free(rename.agent);
                gpa.free(rename.title);
            },
            .submit => |prompt| {
                gpa.free(prompt.agent);
                gpa.free(prompt.text);
            },
            .subscribe,
            .unsubscribe,
            .interrupt,
            .change_dir,
            => |text| gpa.free(text),
            .dialog_reply => |reply| reply.deinit(gpa),
            .run_action => |action| {
                gpa.free(action.agent);
                gpa.free(action.name);
                gpa.free(action.args.text);
            },
            .stop_job => |job| gpa.free(job.id),
            .sandbox_run => |check| {
                gpa.free(check.command);
                for (check.args) |arg| gpa.free(arg);
                gpa.free(check.args);
                gpa.free(check.cwd);
            },
            .attach => |attach| {
                gpa.free(attach.name);
                gpa.free(attach.options.text);
                actions.freeUiActions(gpa, attach.actions);
                for (attach.accept) |mime| gpa.free(mime);
                gpa.free(attach.accept);
                for (attach.option_maps) |path| gpa.free(path);
                gpa.free(attach.option_maps);
            },
            .detach,
            .restart,
            .status,
            .stop,
            => {},
        }
    }
};

/// Where the last `max` bytes of `output` from `tool_output` start: at the
/// start of a line when one begins there, or else at the first whole UTF-8
/// character.
pub fn outputTail(output: []const u8, max: usize) usize {
    if (output.len <= max) return 0;
    const from = output.len - max;
    if (std.mem.findScalarPos(u8, output[0 .. output.len - 1], from - 1, '\n')) |newline| return newline + 1;
    var start = from;
    while (start < output.len and output[start] & 0xc0 == 0x80) start += 1;
    return start;
}

/// Blocking contract for `Sink.send`.
pub const SinkMode = enum {
    /// `send` may block until the receiver consumes the message.
    blocking,
    /// `send` never blocks; returns false immediately if the receiver cannot accept.
    nonblocking,
};

/// Message sink for type `T`. `send` takes ownership of the message and
/// returns true. If the receiver is gone or rejects it, `send` returns false
/// and the sender must free the message.
pub fn Sink(comptime T: type, comptime mode: SinkMode) type {
    return struct {
        ctx: *anyopaque,
        sendFn: *const fn (ctx: *anyopaque, message: T) bool,

        const Self = @This();

        pub fn send(self: Self, message: T) bool {
            return self.sendFn(self.ctx, message);
        }

        pub fn eql(self: Self, other: Self) bool {
            return self.ctx == other.ctx and self.sendFn == other.sendFn;
        }

        /// Widens a nonblocking sink to a blocking sink type.
        pub fn mayBlock(self: Self) Sink(T, .blocking) {
            if (mode != .nonblocking) @compileError("this sink may wait already");
            return .{ .ctx = self.ctx, .sendFn = self.sendFn };
        }
    };
}

const testing = std.testing;

const Counter = struct {
    taken: usize = 0,

    fn send(ctx: *anyopaque, _: u8) bool {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.taken += 1;
        return true;
    }
};

test "a sink that never waits can stand where a sink that may wait is taken, and reaches the same receiver" {
    comptime std.debug.assert(Sink(u8, .blocking) != Sink(u8, .nonblocking));
    var counter: Counter = .{};
    const quick: Sink(u8, .nonblocking) = .{ .ctx = &counter, .sendFn = Counter.send };
    const any: Sink(u8, .blocking) = quick.mayBlock();
    try testing.expect(any.send(1));
    try testing.expect(quick.send(2));
    try testing.expectEqual(2, counter.taken);
}

test "the tail of output starts at a line, or inside a line longer than the tail" {
    try testing.expectEqualStrings("bbbb\n", "aaaa\nbbbb\n"[outputTail("aaaa\nbbbb\n", 5)..]);
    try testing.expectEqualStrings("cc\n", "aaaa\nbbbb\ncc\n"[outputTail("aaaa\nbbbb\ncc\n", 6)..]);
    try testing.expectEqualStrings("short\n", "short\n"[outputTail("short\n", 10)..]);
    const long = "xxxxxxxxé\n";
    try testing.expectEqualStrings("é\n", long[outputTail(long, 3)..]);
    try testing.expectEqualStrings("\n", long[outputTail(long, 2)..]);
    try testing.expectEqualStrings("xxé\n", long[outputTail(long, 5)..]);
}
