//! The protocol between the core and its clients: requests from any client,
//! and responses and messages from the core.

const std = @import("std");
const owned = @import("../base/owned.zig");

const meter = @import("meter.zig");
const dialogs = @import("dialog.zig");
const actions = @import("actions.zig");
pub const ui_content = @import("content.zig");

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

/// A message for the user with optional notification text.
pub const Notice = struct {
    /// Severity level.
    kind: Kind,
    /// MIME-bundled content of the notice, negotiated via `attach.accept`.
    /// Empty omits the notice from the transcript.
    content: Bundle = .{},
    /// The ids of the agents that the notice is about. Empty for the
    /// session.
    agents: []const []const u8 = &.{},
    /// Optional plain-text OS/terminal notification payload.
    alert: ?Alert = null,

    /// Notice severity.
    pub const Kind = enum { err, warning, info };

    /// A notification outside the transcript.
    pub const Alert = struct {
        /// Optional notification title.
        title: ?[]const u8 = null,
        /// Notification text.
        body: []const u8,
    };

    pub fn text(self: Notice) []const u8 {
        return self.content.plainText();
    }

    pub fn initPlain(gpa: std.mem.Allocator, kind: Kind, msg: []const u8) std.mem.Allocator.Error!Notice {
        return .{ .kind = kind, .content = try Bundle.initPlain(gpa, msg) };
    }
};

/// User-facing visual or rich content displayed inline in the transcript.
pub const Display = struct {
    /// Parts in display order.
    parts: Body = &.{},
    /// Unix milliseconds.
    time: i64,
};

/// Updatable content surface owned by the session.
pub const Surface = struct {
    /// Stable identifier within the session (e.g. "walkthrough", "arch-diagram").
    id: []const u8,
    /// Agent that last updated this surface, or empty when an extension updated it.
    agent: []const u8 = "",
    /// Short heading shown in the surface pane header.
    title: []const u8 = "",
    /// MIME-bundled parts rendered inside the surface.
    parts: Body = &.{},
    /// Optional structured JSON payload delivered to interactive surface views
    /// without altering `parts`.
    data: Json = .{},
    /// Explicit allowlist of session action names that interactive content on
    /// this surface may invoke via `action_run`. Empty by default.
    actions: []const []const u8 = &.{},
    /// Monotonic revision counter for this surface, starting at 1.
    version: u64 = 1,
    /// Unix milliseconds when this surface was last updated.
    updated_ms: i64 = 0,

    pub fn dupe(self: Surface, gpa: std.mem.Allocator) std.mem.Allocator.Error!Surface {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: Surface, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Removal notification for a session surface.
pub const SurfaceRemove = struct {
    /// Identifier of the removed surface.
    id: []const u8,
};

/// Conversation history was compacted.
pub const Compaction = struct {
    /// Token count before compaction.
    tokens_before: u64,
    /// Token count after compaction.
    tokens_after: u64,
    /// Duration in milliseconds.
    elapsed_ms: ?u64 = null,
};

pub const Block = ui_content.Block;
pub const Content = ui_content.Content;
pub const Part = ui_content.Part;
pub const Body = ui_content.Body;
pub const Bundle = ui_content.Bundle;
pub const Usage = meter.Usage;
pub const Used = meter.Used;

/// An agent's last provider request and context size, and the totals of
/// the agent and the agents below it, with what they cost.
pub const UsageReport = struct {
    /// The model of the request, as `provider/name`.
    model: []const u8,
    /// Token counts for the request.
    request: Usage,
    /// By model, also those of the agents below it.
    session: Used,
    /// The cost of `session` at the current prices.
    cost: meter.Spent = .{},
    /// In USD, by model. A model without a price is not in it.
    costs: std.json.ArrayHashMap(f64) = .{},
    /// How many tokens the agent's conversation holds after this request.
    context_tokens: u64,
    /// How many tokens the model can hold. Zero when unknown.
    context_window: u32,
};

/// Current core activity, such as "Working" during a run.
pub const Activity = struct {
    /// Current activity label.
    text: []const u8,
    /// In percent, when it is known.
    progress: ?u8 = null,
};

/// A retry of a failed model request.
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
        owned.deinit(gpa, self);
    }
};

/// How much the model reasons before it answers.
pub const Level = enum { off, low, medium, high, max };

pub const default_level: Level = .medium;
pub const Action = Available;
pub const Dialog = dialogs.Dialog;
pub const Available = actions.Available;
pub const UiAction = actions.UiAction;

/// The model that answers an agent's next request.
pub const Selection = struct {
    /// The id of the agent.
    agent: []const u8,
    /// Selected model name.
    model: []const u8,
    /// How much the model reasons. Null for a model without reasoning.
    level: ?Level,
};

/// Decision for a sandboxed command check: allow with profile or deny.
pub const Checked = struct {
    /// Whether the command may run.
    verdict: Verdict,
    /// The real program.
    path: []const u8 = "",
    /// The Seatbelt profile that the command runs under.
    profile: []const u8 = "",
    /// Why the command does not run.
    reason: []const u8 = "",
    /// `NAME=value`: the variables that the command gets besides the caller's.
    env: []const []const u8 = &.{},

    /// Permission to execute a command.
    pub const Verdict = enum { allow, deny };

    pub fn deinit(self: Checked, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Root agent settings and available models.
pub const Session = struct {
    /// The session id, which is the root agent's id. A recorded session's
    /// file has this name.
    id: []const u8 = "",
    /// `provider/name`. Empty until a model can be used; a `selection`
    /// arrives when one is.
    model: []const u8,
    /// How much the model reasons. Null for a model without reasoning.
    level: ?Level = null,
    /// Root working directory.
    cwd: []const u8,
    /// The models that can be selected, in order.
    models: []const Choice = &.{},
    /// The values that extensions published, by name. Empty when there
    /// are none.
    vars: Json = .{},

    /// A selectable model and its supported reasoning levels.
    pub const Choice = struct {
        /// `provider/name`.
        name: []const u8,
        /// The levels that it supports, in order. Empty for a model
        /// without reasoning.
        levels: []const Level = &.{},
        /// Its prices. Null when they are unknown.
        cost: ?meter.Cost = null,
    };

    pub fn deinit(self: Session, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// An agent in the tree (the root or a child agent).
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
    /// Its working directory.
    cwd: []const u8,
    /// Its model as `provider/name`. Empty when no model can be used.
    model: []const u8 = "",
    /// Its reasoning level. Null when its model does not reason.
    level: ?Level = null,

    pub fn deinit(self: Agent, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// An agent's run state.
pub const AgentState = struct {
    /// When the current run started, in Unix milliseconds. Null while the
    /// agent is idle.
    started_ms: ?i64 = null,
    /// How the last run ended. Null while the agent runs, and before its
    /// first run in this core.
    ended: ?Ended = null,
    /// What the agent does now, such as "Working". Null when it shows
    /// none.
    activity: ?Activity = null,
    /// The retry of a failed model request. Null when the agent does not
    /// retry.
    retry: ?Retry = null,
    /// The number of tool calls in its current run, or in its last run when
    /// it is idle. Calls made inside other calls are not counted.
    calls: u32 = 0,
    /// Unix milliseconds when the agent was last active. 0 when unknown.
    active_ms: i64 = 0,

    /// Outcome of the last run.
    pub const Ended = struct {
        /// Final run state.
        reason: Reason,
        /// When the run ended, in Unix milliseconds.
        time: i64,
        /// The first error of the run. Null when the run had none.
        @"error": ?[]const u8 = null,

        /// Reason the run ended.
        pub const Reason = enum {
            completed,
            interrupted,
            failed,
            paused,
        };
    };

    pub fn deinit(self: AgentState, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// An agent and its run state. The wire carries the fields of both in one
/// object.
pub const AgentSnapshot = struct {
    /// Agent metadata.
    agent: Agent,
    /// Current run state.
    state: AgentState = .{},

    comptime {
        for (@typeInfo(AgentState).@"struct".field_names) |name| {
            std.debug.assert(!@hasField(Agent, name));
        }
    }

    pub fn jsonStringify(self: AgentSnapshot, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        try writeFields(json, self.agent);
        try writeFields(json, self.state);
        try json.endObject();
    }

    fn writeFields(json: *std.json.Stringify, value: anytype) std.Io.Writer.Error!void {
        inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |name| {
            const field = @field(value, name);
            const skip = @typeInfo(@TypeOf(field)) == .optional and field == null and
                !json.options.emit_null_optional_fields;
            if (!skip) {
                try json.objectField(name);
                try json.write(field);
            }
        }
    }

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!AgentSnapshot {
        const value = try std.json.innerParse(std.json.Value, arena, source, options);
        return jsonParseFromValue(arena, value, options) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.UnexpectedToken,
        };
    }

    pub fn jsonParseFromValue(
        arena: std.mem.Allocator,
        value: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!AgentSnapshot {
        var shared = options;
        shared.ignore_unknown_fields = true;
        return .{
            .agent = try std.json.innerParseFromValue(Agent, arena, value, shared),
            .state = try std.json.innerParseFromValue(AgentState, arena, value, shared),
        };
    }

    pub fn deinit(self: AgentSnapshot, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// A background job managed by the core (a backgrounded tool call or child agent).
pub const Job = struct {
    /// `<session id>/<number>`, where the number is the job's number. Job
    /// numbers and agent numbers are independent.
    id: []const u8,
    /// Id of the agent that started this job.
    agent: []const u8,
    /// Tool call id that started this job.
    call: []const u8 = "",
    /// Tool name that started this job.
    tool: []const u8,
    /// Short one-line description for display.
    summary: []const u8 = "",
    /// Live one-line progress text reported while running, or empty when unset.
    progress: []const u8 = "",
    /// Styled spans from `render_progress`, or empty for default UI rendering.
    display: Block = .{},
    /// Unix milliseconds when the job started.
    started_ms: i64,
    /// Terminal state, or null while running.
    status: ?Job.Status = null,
    /// Exit code or signal number when `status` is `exited` or `signal`.
    code: ?u32 = null,
    /// Rendered final result body once ended.
    result: Body = &.{},
    /// Unix milliseconds when the job ended, or null while running.
    ended_ms: ?i64 = null,

    /// Final job state.
    pub const Status = enum { completed, failed, stopped, exited, signal };

    pub fn deinit(self: Job, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// The response to `attach`: the state of the session when the UI
/// attached. The messages after it change that state.
pub const Attached = struct {
    /// The options of the UI, after the `ui_attach` hooks. Empty when the
    /// UI sent none.
    options: Json = .{},
    /// Session state at attachment.
    snapshot: Snapshot,

    pub fn deinit(self: Attached, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// The state of a session at the time of a response. The messages that
/// follow the response change it.
pub const Snapshot = struct {
    /// Current session metadata.
    session: Session,
    /// The open dialogs, oldest first.
    dialogs: []const Dialog = &.{},
    /// The agents in the tree and their run states, the root first and each
    /// child agent after the agent that started it.
    agents: []const AgentSnapshot = &.{},
    /// Background jobs currently in the job table (running and ended), oldest first.
    jobs: []const Job = &.{},
    /// Active surfaces currently in the session, in creation order.
    surfaces: []const Surface = &.{},
    /// Null before the first request of the session.
    usage: ?UsageReport = null,

    pub fn deinit(self: Snapshot, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Parameters for `status`. The result always holds `session`. Each flag
/// adds one field to the result.
pub const StatusRequest = struct {
    /// The agent for `details` and `usage`. The default is the root agent.
    agent: ?[]const u8 = null,
    /// Whether the result holds `AgentDetails` for `agent`.
    details: bool = false,
    /// Whether the result holds every agent in the tree with its run state.
    agents: bool = false,
    /// Whether the result holds the background jobs in the job table.
    jobs: bool = false,
    /// Whether the result holds the open dialogs.
    dialogs: bool = false,
    /// Whether the result holds the selectable models.
    models: bool = false,
    /// Whether the result holds the usage report for `agent`.
    usage: bool = false,
    /// Whether the result holds the session variables object.
    vars: bool = false,
};

/// The result of `status`.
pub const Status = struct {
    /// Session summary.
    session: SessionInfo,
    /// Selected agent details.
    details: ?AgentDetails = null,
    /// Agent tree with run states.
    agents: ?[]const AgentSnapshot = null,
    /// Background jobs.
    jobs: ?[]const Job = null,
    /// Open dialogs.
    dialogs: ?[]const Dialog = null,
    /// Selectable models.
    models: ?[]const Session.Choice = null,
    /// Token usage and costs.
    usage: ?UsageReport = null,
    /// Session variables.
    vars: ?Json = null,

    pub fn deinit(self: Status, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Response to a single request: result or error. The core answers each
/// request once in arrival order; clients match responses by `id`.
pub const Response = struct {
    id: RequestId,
    outcome: Outcome,

    /// The request result or error.
    pub const Outcome = union(enum) {
        result: Result,
        err: Error,
    };

    /// Per-method result payload. Void variants confirm completion (for
    /// `prompt_send`, that the prompt is queued behind earlier prompts).
    pub const Result = union(std.meta.Tag(Request.Method)) {
        /// Initial UI options and session snapshot.
        attach: Attached,
        /// The UI detached.
        detach,
        /// The subscription is active.
        subscribe,
        /// The subscription ended.
        unsubscribe,
        /// The core accepted the replay. Wait for `replay_ended` before using the transcript.
        replay,
        /// The core accepted the prompt. It can still be queued.
        prompt_send,
        /// The core accepted the event for all target agents.
        event_send,
        /// The core processed the interrupt request.
        interrupt,
        /// The core applied the agent update.
        agent_update,
        /// Return value of an extension action encoded as JSON, or null for
        /// core actions and actions that return nothing.
        action_run: Json,
        /// The core accepted the stop request. Track completion with `job_ended`.
        job_stop,
        /// The surface is absent.
        surface_remove,
        /// The core processed the dialog reply.
        dialog_reply,
        /// The core processed the UI action reply.
        action_reply,
        /// Verdict and optional profile for a shimmed command.
        sandbox_run: Checked,
        /// Outcome of a restart request: `restarting`, `reloaded`, `pending`
        /// (with `reason`), or `cancelled`.
        restart: RestartResult,
        /// Session state and the requested details.
        status: Status,
        /// The core accepted the shutdown request.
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
            /// To `action_run`, `dialog_reply` and `action_reply`: the
            /// sender is not attached.
            not_attached,
            /// To `prompt_send`: the core had no room for the prompt.
            refused,
            /// To `agent_update`: no model with this name can be selected.
            unknown_model,
            /// To `prompt_send` and `agent_update`: no model can be used yet.
            no_model,
            /// To `restart`: the core cannot restart now, or the UI sent
            /// more before the response. To `event_send`: an agent's event
            /// list is full or the agent is stopping. To `agent_update` with
            /// `cwd`: the agent is not idle. To any method: the core cannot
            /// take it now, for example when it is out of memory.
            busy,
            /// To `restart`: this core cannot restart.
            restart_failed,
            /// To `action_run`: no action has this name, or it cannot run
            /// now. To `dialog_reply`: the dialog is not open. To
            /// `action_reply`: no action with this id waits for this
            /// connection.
            unknown_action,
            /// To `action_run`: the extension action raised an error or was
            /// interrupted.
            action_failed,
            /// To `subscribe`, `unsubscribe`, `replay`, `prompt_send`,
            /// `event_send`, `interrupt`, `action_run`, `agent_update` and
            /// `status`: no agent of the session has this id.
            unknown_agent,
            /// To `job_stop`: no job of this session has this id.
            unknown_job,
            /// The method is not offered here.
            unsupported,
            /// The params do not fit the method. To `agent_update`: `cwd`
            /// is not a directory. To `surface_remove`: `id` is empty.
            invalid,
            /// The client could not read the result. The core never sends it.
            unreadable,
        };
    };

    pub fn deinit(self: Response, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Parameters for `replay`.
pub const ReplayRequest = struct {
    /// Agent id to replay (`<session id>/<n>`, or `<session id>` for the root).
    agent: []const u8 = "",
    /// Cursor from an earlier `replay_ended` to fetch the preceding page.
    /// Null replays through the latest history and any active run.
    before: ?u64 = null,
    /// Target number of history records to replay, extended back to an
    /// enclosing turn boundary so tool results stay paired with their calls.
    /// Null replays from the agent's first record.
    limit: ?u32 = null,
    /// Whether replies come as `reply_started` and deltas. When false, each
    /// completed reply comes as one `reply`, while in-progress streamed
    /// replies and `tool_output` are omitted.
    stream: bool = true,
};

/// Parameters for `subscribe`.
pub const Subscription = struct {
    /// Agent id (`<session id>/<n>`, or `<session id>` for the root).
    agent: []const u8,
    /// Whether the agent's replies come as `reply_started` and deltas, with
    /// `tool_output` and `tool_progress`. Otherwise each reply comes as one
    /// `reply` once the session records it, followed by its calls, and
    /// `tool_output` and `tool_progress` do not come.
    stream: bool = true,
};

/// Payload of `replay_started`.
pub const ReplayStart = struct {
    /// True when the replay carries an older page requested with `before`.
    prepend: bool = false,
};

/// Payload of `replay_ended`.
pub const ReplayEnd = struct {
    /// Pass as `before` to fetch the preceding page, or null when no earlier
    /// history remains.
    cursor: ?u64 = null,
};

/// Parameters for `restart`.
pub const RestartRequest = struct {
    /// How to handle active work during a restart.
    pub const Mode = enum {
        /// Reload in place when unchanged, or wait for the next safe point to exec.
        auto,
        /// Interrupt running work and exec immediately.
        force,
        /// Cancel a latched restart that has not started replacing the core.
        cancel,
    };

    /// Restart policy. Defaults to `auto`.
    mode: Mode = .auto,
};

/// Result of `restart`.
pub const RestartResult = struct {
    /// How the core handled the restart.
    pub const Outcome = enum {
        /// The core is replacing itself with the binary on disk now.
        restarting,
        /// The restart is latched for the next safe point.
        pending,
        /// A latched restart was cancelled, or none was pending.
        cancelled,
        /// Configuration and extensions were reloaded in place without exec.
        reloaded,
    };

    /// Result of the restart request.
    outcome: Outcome = .restarting,
    /// Why the restart is waiting when `outcome` is `pending`.
    reason: []const u8 = "",
};

/// Payload of `restart_pending`.
pub const RestartPending = struct {
    /// Progress of a pending restart.
    pub const State = enum { none, waiting, forcing };

    /// Current restart state.
    state: State = .none,
    /// Reason for the delay.
    reason: []const u8 = "",
};

/// Summary of the running session.
pub const SessionInfo = struct {
    /// Session id.
    id: []const u8 = "",
    /// Root working directory.
    cwd: []const u8 = "",
    /// Session title.
    title: []const u8 = "",
    /// Short transcript preview.
    preview: []const u8 = "",
    /// Overall session state.
    state: State = .idle,
    /// The activity of a running agent, the activity of the oldest open
    /// dialog, or the error of a failed run. Empty when there is none.
    activity: []const u8 = "",
    /// Number of running background jobs in the session.
    jobs: u32 = 0,

    /// Session state across all agents.
    pub const State = enum {
        /// No agent runs.
        idle,
        /// An agent runs.
        running,
        /// A dialog waits for the user.
        waiting,
        /// No agent runs and the root agent's last run failed.
        failed,
    };

    pub fn deinit(self: SessionInfo, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Prompt cache status for the root session.
pub const CacheInfo = struct {
    /// Idle cache warming status.
    warming: CacheWarmingInfo = .{},
};

/// Status of idle prompt cache warming for the root session.
pub const CacheWarmingInfo = struct {
    /// Current warming state.
    state: State = .idle,
    /// Derived interval between warm pings in seconds, when warming can run.
    interval_s: ?u32 = null,
    /// Seconds until the next scheduled ping while `state` is `waiting`.
    next_in_s: ?u32 = null,
    /// Total warm pings completed in this session.
    pings: u32 = 0,
    /// Total USD spent on warm pings in this session.
    cost_usd: f64 = 0,
    /// Why warming is stopped or unavailable, when applicable.
    reason: ?Reason = null,

    /// Current cache warming phase.
    pub const State = enum { idle, waiting, pinging, stopped, unavailable };

    /// Reason cache warming stopped or is unavailable.
    pub const Reason = enum {
        break_even,
        max_idle,
        cache_miss,
        failed,
        no_cost,
        no_discount,
        small_prefix,
        threads,
        disabled,
    };
};

/// Agent settings, process information and activity counts.
pub const AgentDetails = struct {
    /// Session id.
    id: []const u8 = "",
    /// Agent id.
    agent: []const u8 = "",
    /// Agent name.
    agent_name: []const u8 = "",
    /// Agent title.
    title: []const u8 = "",
    /// Working directory.
    cwd: []const u8 = "",
    /// Session journal path.
    journal_path: []const u8 = "",
    /// Journal size in bytes when available.
    journal_bytes: ?u64 = null,
    /// Core socket path.
    socket_path: []const u8 = "",
    /// Core process id.
    pid: u32 = 0,
    /// Selected model.
    model: []const u8 = "",
    /// Reasoning level.
    level: ?Level = null,
    /// Attached UI count.
    clients: u32 = 0,
    /// Agent count including the root.
    agents: u32 = 0,
    /// Running agent count.
    active_agents: u32 = 0,
    /// Running job count.
    running_jobs: u32 = 0,
    /// Total job count.
    total_jobs: u32 = 0,
    /// User message count.
    user_messages: u32 = 0,
    /// Assistant message count.
    assistant_messages: u32 = 0,
    /// Tool call count.
    tool_calls: u32 = 0,
    /// Tool result count.
    tool_results: u32 = 0,
    /// Compaction count.
    compactions: u32 = 0,
    /// Root prompt cache status when available.
    cache: ?CacheInfo = null,

    pub fn deinit(self: AgentDetails, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// A user's prompt and the time it was recorded.
pub const Prompt = struct {
    /// Prompt text.
    text: []const u8,
    /// The id of the agent that sent the prompt, or empty for the user.
    from: []const u8 = "",
    /// Attached images.
    images: []const ui_content.Image = &.{},
    /// Unix milliseconds.
    time: i64,
};

/// The number of the agent `id` in its session's tree, in decimal. The
/// root agent's id is the session id, and its number is 0. Agent N's id is
/// the session id, then `/N`.
pub fn agentNumber(id: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, id, '/') orelse return "0";
    return id[slash + 1 ..];
}

/// A prompt in an agent's queue.
pub const QueuedPrompt = struct {
    /// Identifies the prompt while it is queued. Unique within a core.
    id: u32,
    /// Prompt text.
    text: []const u8,
    /// The id of the agent that sent the prompt, or empty for the user.
    from: []const u8 = "",
    /// Attached images.
    images: []const ui_content.Image = &.{},
};

/// A message and the agent whose subscription it belongs to. The sink that
/// takes it owns `message` and copies `agent` to keep it.
pub const Delivery = struct {
    /// The subscribed agent. Null for a response and for a message about
    /// the whole session.
    agent: ?[]const u8 = null,
    message: Message,

    /// Frees a delivery that owns its agent and its message.
    pub fn deinit(self: Delivery, gpa: std.mem.Allocator) void {
        if (self.agent) |agent| gpa.free(agent);
        self.message.deinit(gpa);
    }
};

/// A message that the core sends without a request.
pub const Message = union(enum) {
    /// A request result or error with the original request id. Uses the response envelope.
    response: Response,
    /// Begins replaying an agent's transcript: earlier conversation and, when
    /// `prepend` is false, any active run. Sent after the response to `replay`
    /// and after a resync. When `prepend` is false, the replay replaces any
    /// earlier transcript items.
    replay_started: ReplayStart,
    /// Ends the replay for this agent. The cursor identifies the preceding page.
    replay_ended: ReplayEnd,
    /// The core dropped messages for this client. The core replays each
    /// subscribed agent's transcript and sends state updates.
    resync,
    /// User prompt replayed from the session, or a prompt that a hook
    /// added. `time` is when the session recorded it, in Unix
    /// milliseconds.
    user_message: Prompt,
    /// A prompt joined the end of the subscribed agent's queue. Sent when
    /// it does and at the end of a replay, in queue order.
    queued_prompt: QueuedPrompt,
    /// A reply starts. Comes before its first text, thinking or call.
    /// `time` is when the session recorded the reply, in Unix
    /// milliseconds.
    reply_started: struct {
        /// Reply timestamp in Unix milliseconds.
        time: i64,
    },
    /// Append this text to the current reply.
    text_delta: []const u8,
    /// Append this text to the current reply's reasoning.
    thinking_delta: []const u8,
    /// Discards trailing streamed bytes and uncommitted tool calls from a failed
    /// attempt that is about to be retried, or removes a streaming tool call
    /// when its partial or completed view hides it.
    stream_discarded: struct {
        /// Trailing UTF-8 bytes to remove from the reply.
        text: u64 = 0,
        /// Trailing UTF-8 bytes to remove from reasoning.
        thinking: u64 = 0,
        /// Tool call ids to discard.
        calls: []const []const u8 = &.{},
    },
    /// A finished reply, sent in place of `reply_started` and its deltas to a
    /// subscription or replay without `stream`. `time` is when the session
    /// recorded it. The reply's calls follow as `tool_call` messages.
    reply: struct {
        /// Reply timestamp in Unix milliseconds.
        time: i64,
        /// Complete reasoning text.
        thinking: []const u8,
        /// Complete reply text.
        text: []const u8,
    },
    /// Tool call initiated by the model, with rendered display arguments.
    tool_call: struct {
        /// Call id for subsequent updates and results.
        id: []const u8,
        /// The call that this call runs inside, such as a call that a Lua
        /// script makes. Null for a call that the agent's model makes.
        parent: ?[]const u8 = null,
        /// A namespaced tool's name has the form `namespace/tool`, as
        /// `toolName` returns it. Tool action names and job tools follow
        /// the same rule.
        name: []const u8,
        /// One short line after the name of the tool.
        summary: Block,
        /// Expanded call view as MIME-bundled parts. If empty, the open call displays `summary`.
        body: Body = &.{},
        /// True while the model is still streaming the call's arguments. Later
        /// `tool_call` messages with the same `id` and `streaming = true` update
        /// the partial summary in place, and a final `tool_call` with
        /// `streaming = false` replaces it once the arguments are complete.
        streaming: bool = false,
    },
    /// A call started to run. `started_ms` is the wall-clock time, in
    /// Unix milliseconds. `actions` are the actions of the call while it
    /// runs, named `tool.action`. A replay holds one for each running call.
    tool_started: struct {
        /// Tool call id.
        call_id: []const u8,
        /// Start time in Unix milliseconds.
        started_ms: i64,
        /// Actions available during execution.
        actions: []const Action,
    },
    /// Text that a running call printed, which follows the text of the
    /// earlier `tool_output` of the call. It ends at the end of a line.
    /// A client can drop it, since `tool_result` takes its place. A replay
    /// holds the end of the output of each running call in one message.
    tool_output: struct {
        /// Tool call id.
        call_id: []const u8,
        /// Output to append.
        text: []const u8,
    },
    /// Live one-line progress reported by a running tool call (foreground or
    /// background). Cleared when `tool_result` (foreground) or `job_ended`
    /// (background) arrives. `display` holds styled spans from `render_progress`
    /// when defined, or is empty for default UI rendering.
    tool_progress: struct {
        /// Tool call id.
        call_id: []const u8,
        /// Current progress label.
        text: []const u8,
        /// Styled progress label or an empty block for default rendering.
        display: Block = .{},
    },
    /// Completed tool call. `summary` is the collapsed one-line label;
    /// `body` holds the MIME-bundled parts shown when open. `time` is when the
    /// session recorded the result, in Unix milliseconds. `elapsed_ms` is the
    /// call duration in milliseconds when recorded.
    tool_result: struct {
        /// Tool call id.
        call_id: []const u8,
        /// True for a failed call.
        is_error: bool,
        /// Collapsed result label.
        summary: Block,
        /// Expanded result parts.
        body: Body = &.{},
        /// Result timestamp in Unix milliseconds.
        time: i64,
        /// Call duration in milliseconds when available.
        elapsed_ms: ?u64 = null,
    },
    /// A line for the user. A notice that lists agents goes to each
    /// connection subscribed to one of them. A notice that lists none goes
    /// to each subscriber. A notice that comes while no connection can get
    /// it waits for the next subscriber.
    notice: Notice,
    /// Conversation history was compacted.
    compaction: Compaction,
    /// Something happened outside the conversation. The model gets it as an event, not as a prompt.
    /// `body` holds optional MIME-bundled parts for rich rendering in UIs.
    event: struct {
        /// Event source label.
        source: []const u8,
        /// Event text.
        text: []const u8,
        /// Additional display parts.
        body: Body = &.{},
    },
    /// User-facing visual or rich content displayed inline in the transcript.
    /// Never enters model history.
    display: Display,
    /// A session surface was created or updated. Broadcast to all attached
    /// clients. Never enters model history.
    surface_updated: Surface,
    /// A session surface was removed or evicted. Broadcast to all attached
    /// clients.
    surface_removed: SurfaceRemove,
    /// The root agent's working directory changed. Each agent's own
    /// directory is in its `agent_updated`.
    session: struct {
        /// Session id.
        id: []const u8,
        /// New working directory.
        cwd: []const u8,
    },
    /// The model or the reasoning level changed. Requests that already
    /// run keep the selection they started with. Arrives before the
    /// response to the request that changed it.
    selection: Selection,
    /// The models that can be selected changed. They take the place of
    /// the `models` of the session.
    models: []const Session.Choice,
    /// The subscribed agent's usage. Sent after each request of the agent
    /// or an agent below it (including failed or interrupted requests),
    /// when a price changes, and on `subscribe` and `resync`.
    usage: UsageReport,
    /// Actions the subscribed agent can run now, replacing earlier ones.
    /// Sent on `subscribe`, on `resync`, and when they change. The
    /// actions of running calls are in `tool_started`.
    actions: []const Available,
    /// A semantic dialog opens and requests one reply from the user. Sent
    /// to each subscriber, and again for each open dialog when a client
    /// first subscribes. A client ignores an id that is already open.
    dialog_opened: Dialog,
    /// A dialog ended: it was answered, cancelled or closed. Sent to each
    /// subscriber. A client ignores an id that is not open.
    dialog_closed: u32,
    /// An agent joined the tree. Agents stay in the tree for the life of
    /// the core. Sent to each subscriber.
    agent_started: AgentSnapshot,
    /// An agent's metadata or run state changed. Sent to each subscriber.
    /// The update that starts a run comes before the run's `prompt_started`.
    agent_updated: AgentSnapshot,
    /// A background job started (or was re-activated). Sent to each subscriber.
    job_started: Job,
    /// A background job ended. Sent to each subscriber.
    job_ended: struct {
        /// Background job id.
        id: []const u8,
        /// Final job state.
        status: Job.Status,
        /// Exit code or signal number when applicable.
        code: ?u32 = null,
        /// Result parts.
        result: Body = &.{},
        /// End time in Unix milliseconds.
        ended_ms: i64,
    },
    /// A background job was removed from the job table (closed or reaped).
    job_removed: []const u8,
    /// Values that extensions published, by name, which take the place of
    /// the ones before. A null value removes one. Values not named stay.
    vars: Json,
    /// The queued prompt `id` left the subscribed agent's queue and entered
    /// the conversation. `time` is when the session recorded it, in Unix
    /// milliseconds.
    prompt_started: struct {
        /// Queued prompt id.
        id: u32,
        /// Recording time in Unix milliseconds.
        time: i64,
    },
    /// An interrupt took the first `count` prompts off the subscribed
    /// agent's queue. `text` joins the user's prompts among them in queue
    /// order with blank lines, and `images` holds their attached images.
    /// A `count` of 0 after an attach returns prompts interrupted while no
    /// UI was attached.
    prompts_returned: struct {
        /// Number of prompts removed from the queue.
        count: u32,
        /// Returned user prompts separated by blank lines.
        text: []const u8,
        /// Images from the returned prompts.
        images: []const ui_content.Image = &.{},
    },
    /// Refreshed UI options after an in-place reload re-ran `ui_attach` hooks.
    ui_options: Json,
    /// A restart is latched and waiting or forcing, or the latch was cleared
    /// (`state` is `none`). Sent to every attached UI.
    restart_pending: RestartPending,
    /// The core is replacing itself with the binary on disk now. Attached UIs
    /// detach and re-attach on the same connection.
    restarting,
    /// Asks an attached UI to run one of its own actions (declared in
    /// `attach.actions`). The UI sends one `action_reply` with this `id`.
    /// Each UI gets its own id, and an id is never used again.
    action_run: struct {
        /// UI action id to return in `action_reply`.
        id: u32,
        /// Registered UI action name.
        name: []const u8,
        /// JSON arguments.
        args: Json = .{},
    },
    /// The `action_run` with this id has no caller anymore. The UI can stop
    /// it. A later `action_reply` with this id fails with `unknown_action`.
    action_cancel: u32,

    pub fn deinit(self: Message, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// A UI's reply to `action_run`.
pub const ActionReply = struct {
    /// Id from the UI action message.
    id: u32,
    /// JSON return value on success.
    result: Json = .{},
    /// Failure message instead of a result.
    @"error": ?[]const u8 = null,

    pub fn jsonStringify(self: ActionReply, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        try json.objectField("id");
        try json.write(self.id);
        if (self.@"error") |message| {
            try json.objectField("error");
            try json.write(message);
        } else if (self.result.text.len > 0) {
            try json.objectField("result");
            try json.write(self.result);
        }
        try json.endObject();
    }
};

/// Updates one or more mutable properties of an agent (`model`, `level`,
/// `title`, `cwd`). Null fields stay unchanged; an empty `title` clears it.
/// Changing `cwd` requires the agent to be idle; relative paths start at the
/// agent's current working directory.
pub const AgentUpdate = struct {
    /// Target agent id.
    agent: []const u8,
    /// New model name.
    model: ?[]const u8 = null,
    /// Requested reasoning level.
    level: ?Level = null,
    /// New title or an empty string to clear it.
    title: ?[]const u8 = null,
    /// New working directory.
    cwd: ?[]const u8 = null,
};

/// A command that is about to run through its shim.
pub const SandboxRun = struct {
    /// Command name.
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
        /// Registers a UI with the core. An attached UI can answer dialogs
        /// and receive UI options, restart notices, and UI actions. Like any
        /// client, it receives live agent messages only while subscribed.
        /// The core selects the first matching MIME type in `accept` for each part.
        /// If none match, the core supplies `text/plain`. Images keep their captions.
        attach: struct {
            /// Required on the wire. Must match the core's protocol version.
            version: u32 = version,
            /// UI name used in `name:action`.
            name: []const u8 = "",
            /// Default UI options before attach hooks run.
            options: Json = .{},
            /// Actions this UI can execute.
            actions: []const UiAction = &.{},
            /// Supported MIME types in order of preference.
            accept: []const []const u8 = &.{},
            /// Dotted option paths where arbitrary keys are valid. The first default entry defines the value shape.
            option_maps: []const []const u8 = &.{},
        },
        /// When the sender is attached, the response is the last message
        /// the core sends to it.
        detach,
        /// Subscribes the sender to live events for a live agent: its actions
        /// and future transcript messages. Does not replay past history (use
        /// `replay` for that). A client with a subscription is a subscriber
        /// and receives session-wide messages once. A client that is not
        /// attached first receives the agent's start and run state, and the
        /// start of each agent below it. An agent's id is
        /// `<session id>/<n>`, or `<session id>` alone for the root.
        subscribe: Subscription,
        /// The core stops sending the transcript of the agent with this id.
        /// The sender's other subscriptions stay.
        unsubscribe: []const u8,
        /// Replays an agent's past transcript messages, framed by
        /// `replay_started` and `replay_ended`. When `before` is null, replays the
        /// latest history (all of it if `limit` is null) and any active run. Send
        /// `subscribe` before `replay` so the client misses no live events
        /// between the snapshot and the subscription.
        replay: ReplayRequest,
        /// The user submitted a prompt to the agent with this id. An agent
        /// without a run starts one with its history. When `interrupt` is
        /// true and the agent is busy, interrupts the current turn without a
        /// notice and sends the prompt immediately in the same run.
        /// `images` go to the model with the text when the model reads
        /// images. Otherwise the model gets a note in their place.
        prompt_send: struct {
            /// Target agent id.
            agent: []const u8,
            /// Prompt text.
            text: []const u8,
            /// Attached images in display order.
            images: []const ui_content.Image = &.{},
            /// Interrupt the current turn before delivery. Defaults to false.
            interrupt: bool = false,
        },
        /// Delivers an event to each agent in `agents`. The model receives
        /// it as `<event source="...">`, not as a prompt from the user. A
        /// running agent receives it in its current run. With `run_if_idle`,
        /// an idle agent starts a run. Otherwise the event waits for the
        /// agent's next run. With `interrupt`, ends the current turn of each
        /// running agent so that it reads the event at once. Refused as a
        /// whole, delivering to no agent, when any id is unknown or any
        /// agent's event list is full.
        event_send: struct {
            /// Target agent ids.
            agents: []const []const u8,
            /// Event source label.
            source: []const u8,
            /// Event text.
            text: []const u8,
            /// Interrupt the current turn. Defaults to false.
            interrupt: bool = false,
            /// Start idle agents. Defaults to true.
            run_if_idle: bool = true,
            /// Show the event in the transcript. Defaults to true.
            visible: bool = true,
        },
        /// Ends the run of the agent with this id. The root agent's id is
        /// the session's id. The agents and the jobs that it started keep
        /// running. Its queued prompts come back. Idempotent when not running.
        interrupt: []const u8,
        /// Updates mutable properties (`model`, `level`, `title`, `cwd`) of
        /// the agent with this id. `model` is `provider/name` or the name alone
        /// when unique; `level` is clamped to the nearest supported level and
        /// retained across model switches; empty `title` clears the title;
        /// `cwd` moves an idle agent to a new directory.
        agent_update: AgentUpdate,
        /// Runs a named core, call, or extension action with optional
        /// arguments for the agent with this id. A call action, such as
        /// `tool.stop`, runs on the running call `call_id` and fails
        /// without it. `tool_started` lists the actions of a call. When
        /// `surface` is set, the core verifies `name` is in that surface's
        /// `actions` allowlist.
        action_run: struct {
            /// Target agent id.
            agent: []const u8,
            /// Action name.
            name: []const u8,
            /// Running tool call id for a call action.
            call_id: []const u8 = "",
            /// Surface id for a surface action.
            surface: []const u8 = "",
            /// JSON arguments.
            args: Json = .{},
        },
        /// Stops the running background job with this `<session>/<n>` id.
        job_stop: struct {
            /// Background job id.
            id: []const u8,
        },
        /// Removes the session surface with `id` if present. Broadcasts
        /// `surface_removed` to attached clients and journals the removal for
        /// persisted surfaces. Idempotent when no surface has `id`.
        surface_remove: SurfaceRemove,
        /// The user answered or cancelled an open dialog.
        dialog_reply: dialogs.Reply,
        /// The outcome of the `action_run` with this id: a JSON `result`,
        /// or an `error` message. A null `result` is the result of an
        /// action that returns nothing.
        action_reply: ActionReply,
        /// Shim authorization request for a sandboxed command. May block
        /// waiting for user confirmation.
        sandbox_run: SandboxRun,
        /// Reloads in place when unchanged, or replaces the core process with
        /// the binary on disk while keeping the session. Any client may send
        /// it. At a safe point the response has `outcome = .restarting`
        /// and the core execs right away; otherwise the core latches the
        /// restart (`outcome = .pending`), interrupts live work when
        /// `mode = .force`, or cancels a latched wait when `mode = .cancel`.
        restart: RestartRequest,
        /// Reports the session's state. Optional boolean flags select
        /// additional fields (`details`, `agents`, `jobs`, `dialogs`,
        /// `models`, `usage`, `vars`). Job bodies are plain text unless attached.
        status: StatusRequest,
        /// Shuts down the core for all clients.
        stop,
    };

    pub fn deinit(self: Request, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// The protocol's name of a tool, or of a tool action named
/// `<tool>.<action>`. A namespaced tool's name has the form
/// `namespace/tool`: the first `__` of the tool's own name becomes `/`.
pub fn toolName(gpa: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]u8 {
    const at = std.mem.find(u8, name, "__") orelse return gpa.dupe(u8, name);
    const shown = try gpa.alloc(u8, name.len - 1);
    @memcpy(shown[0..at], name[0..at]);
    shown[at] = '/';
    @memcpy(shown[at + 1 ..], name[at + 2 ..]);
    return shown;
}

/// Whether `shown` is the protocol's name of the tool or tool action `name`.
pub fn isToolName(shown: []const u8, name: []const u8) bool {
    const at = std.mem.find(u8, name, "__") orelse return std.mem.eql(u8, shown, name);
    return shown.len == name.len - 1 and
        std.mem.eql(u8, shown[0..at], name[0..at]) and
        shown[at] == '/' and
        std.mem.eql(u8, shown[at + 1 ..], name[at + 2 ..]);
}

pub fn showToolNames(gpa: std.mem.Allocator, message: *Message) void {
    switch (message.*) {
        .tool_call => |*call| showToolName(gpa, &call.name),
        .tool_started => |*started| showActionNames(gpa, started.actions),
        .actions => |list| showActionNames(gpa, list),
        .job_started => |*job| showToolName(gpa, &job.tool),
        .event => |*event| showToolName(gpa, &event.source),
        .response => |*response| switch (response.outcome) {
            .result => |*result| switch (result.*) {
                .attach => |attached| for (attached.snapshot.jobs) |*job| showToolName(gpa, @constCast(&job.tool)),
                .status => |reported| if (reported.jobs) |jobs| for (jobs) |*job| {
                    showToolName(gpa, @constCast(&job.tool));
                },
                else => {},
            },
            .err => {},
        },
        else => {},
    }
}

fn showActionNames(gpa: std.mem.Allocator, list: []const Available) void {
    for (list) |*action| {
        if (action.source == .core) showToolName(gpa, @constCast(&action.name));
    }
}

fn showToolName(gpa: std.mem.Allocator, name: *[]const u8) void {
    if (std.mem.find(u8, name.*, "__") == null) return;
    const shown = toolName(gpa, name.*) catch return;
    gpa.free(name.*);
    name.* = shown;
}

/// `id` in the form that agents hold. `<session id>/0` names the root,
/// whose id is the bare session id.
pub fn bareId(id: []const u8) []const u8 {
    if (!std.mem.endsWith(u8, id, "/0")) return id;
    const root = id[0 .. id.len - "/0".len];
    if (root.len == 0 or std.mem.findScalar(u8, root, '/') != null) return id;
    return root;
}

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

test "a namespaced tool's protocol name has a slash in place of its first double underscore" {
    const cases = [_][2][]const u8{
        .{ "a__b", "a/b" },
        .{ "a__b__c", "a/b__c" },
        .{ "plain", "plain" },
        .{ "__x", "/x" },
        .{ "a__b.stop", "a/b.stop" },
    };
    for (cases) |case| {
        const shown = try toolName(testing.allocator, case[0]);
        defer testing.allocator.free(shown);
        try testing.expectEqualStrings(case[1], shown);
        try testing.expect(isToolName(case[1], case[0]));
    }
    try testing.expect(!isToolName("a__b", "a__b"));
    try testing.expect(!isToolName("a/c", "a__b"));
}

test "only core actions get protocol tool names" {
    const gpa = testing.allocator;
    const list = try gpa.alloc(Available, 2);
    list[0] = .{ .name = try gpa.dupe(u8, "ns__tool.stop"), .label = try gpa.dupe(u8, "Stop") };
    list[1] = .{ .name = try gpa.dupe(u8, "my__command"), .label = try gpa.dupe(u8, "Run"), .source = .extension };
    var message: Message = .{ .actions = list };
    defer message.deinit(gpa);
    showToolNames(gpa, &message);
    try testing.expectEqualStrings("ns/tool.stop", message.actions[0].name);
    try testing.expectEqualStrings("my__command", message.actions[1].name);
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

test "an agent snapshot is one JSON object that holds the agent's fields and its run state" {
    const snapshot: AgentSnapshot = .{
        .agent = .{ .id = "s/1", .parent = "s", .call = "c", .name = "n", .title = "t", .cwd = "/w" },
        .state = .{
            .ended = .{ .reason = .failed, .time = 7, .@"error" = "boom" },
            .activity = .{ .text = "Reading" },
            .calls = 2,
        },
    };
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    const text = try std.json.Stringify.valueAlloc(testing.allocator, snapshot, options);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\{"id":"s/1","parent":"s","call":"c","name":"n","title":"t","cwd":"/w","model":"",
    ++
        \\"ended":{"reason":"failed","time":7,"error":"boom"},"activity":{"text":"Reading"},"calls":2,"active_ms":0}
    , text);

    const parsed = try std.json.parseFromSlice(AgentSnapshot, testing.allocator, text, .{});
    defer parsed.deinit();
    try testing.expectEqualDeep(snapshot, parsed.value);
}
