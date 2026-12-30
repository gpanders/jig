//! The protocol between the core and its clients: requests from any client,
//! and responses and messages from the core.

const std = @import("std");

const owned = @import("../base/owned.zig");
const actions = @import("actions.zig");
const dialogs = @import("dialog.zig");
const meter = @import("meter.zig");

pub const attachments = @import("attachments.zig");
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
        return jsonParseFromValue(arena, value, options) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.UnexpectedToken,
        };
    }

    pub fn jsonParseFromValue(
        arena: std.mem.Allocator,
        value: std.json.Value,
        _: std.json.ParseOptions,
    ) std.json.ParseFromValueError!Json {
        if (value == .null) return .{};
        return .{ .text = try textOf(arena, value) };
    }

    /// The most arrays and objects of a value that contain each other.
    /// `std.json.Stringify` cannot write a value that nests more than 256 levels.
    pub const depth_max = 128;

    /// The JSON text of `value`. Refuses a value that nests more than `depth_max` levels.
    pub fn textOf(
        arena: std.mem.Allocator,
        value: std.json.Value,
    ) error{ OutOfMemory, UnexpectedToken }![]const u8 {
        if (!nestsWithin(value, depth_max)) return error.UnexpectedToken;
        return std.json.Stringify.valueAlloc(arena, value, .{});
    }

    fn nestsWithin(value: std.json.Value, levels: usize) bool {
        const items = switch (value) {
            .array => |array| array.items,
            .object => |object| object.values(),
            else => return true,
        };
        if (levels == 0) return false;
        for (items) |item| if (!nestsWithin(item, levels - 1)) return false;
        return true;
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
    /// When the core created the notice, in Unix milliseconds. A notice that
    /// waited for a client keeps its original time.
    time: i64 = 0,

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
        return .{ .kind = kind, .content = try .initPlain(gpa, msg) };
    }
};

/// User-facing visual or rich content displayed inline in the transcript.
pub const Display = struct {
    /// Identifies the entry in the agent's transcript. Null when the core
    /// cannot send the entry again.
    id: ?u32 = null,
    /// Parts in display order.
    parts: Body = &.{},
    /// Unix milliseconds.
    time: i64,
};

/// Maximum active views one client may report for a single surface.
pub const max_surface_views = 32;

/// Dimensions of one active UI view displaying a surface.
pub const SurfaceView = struct {
    /// Character columns available to the surface body.
    cols: ?u32 = null,
    /// Character rows available to the surface body.
    rows: ?u32 = null,
    /// Pixel width available to the surface body.
    width: ?u32 = null,
    /// Pixel height available to the surface body.
    height: ?u32 = null,

    pub fn valid(self: SurfaceView) bool {
        const has_cells = self.cols != null or self.rows != null;
        const has_pixels = self.width != null or self.height != null;
        if (!has_cells and !has_pixels) return false;
        if (has_cells) {
            const cols = self.cols orelse return false;
            const rows = self.rows orelse return false;
            if (cols == 0 or rows == 0) return false;
        }
        if (has_pixels) {
            const width = self.width orelse return false;
            const height = self.height orelse return false;
            if (width == 0 or height == 0) return false;
        }
        return true;
    }

    pub fn eql(a: SurfaceView, b: SurfaceView) bool {
        return a.cols == b.cols and a.rows == b.rows and a.width == b.width and a.height == b.height;
    }
};

/// Updatable content surface owned by the session.
pub const Surface = struct {
    /// Stable identifier within the session (e.g. "walkthrough", "arch-diagram").
    id: []const u8,
    /// Agent that owns this surface: the agent that last updated it, or the root
    /// agent when an extension updated it.
    agent: []const u8,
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
    /// Requests that attached UIs open or display this surface. One-shot hint on
    /// live `surface_updated` notifications; stored surfaces keep `false`.
    open: bool = false,

    pub fn dupe(self: Surface, gpa: std.mem.Allocator) std.mem.Allocator.Error!Surface {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: Surface, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Conversation history was compacted.
pub const Compaction = struct {
    /// Identifies the entry in the agent's transcript. Null when the core
    /// cannot send the entry again.
    id: ?u32 = null,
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
pub const ContentResult = ui_content.ContentResult;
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

/// Current core activity, such as "Working" during a turn.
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

/// How the user produced a prompt.
pub const PromptMedium = enum {
    /// Typed text.
    text,
    /// Dictated speech transcribed to text.
    voice,
};

/// Capability category of a model listed by the core.
pub const ModelKind = enum {
    /// Conversational model selectable for an agent.
    chat,
    /// Speech-to-text model used for audio transcription.
    transcription,
};

/// How much the model reasons before it answers.
pub const Level = enum { off, low, medium, high, max };

/// Who receives a post's text: the user and the model, only the user, or
/// only the model.
pub const PostVisibility = enum { both, user, agent };

/// The kind of sender that posted an entry.
pub const PostOrigin = enum {
    /// An agent, directly or through a script that it runs.
    agent,
    /// A Lua extension.
    extension,
    /// A program connected over the protocol.
    client,
    /// Jig itself.
    jig,
};

/// How a post reaches its agent.
pub const PostDelivery = enum {
    /// Ends the agent's current step so that it reads the post at once.
    interrupt,
    /// Arrives before the agent's next request and starts an idle agent.
    queue,
    /// Waits for the agent's next turn.
    @"defer",
};

/// Whether `text` is one segment of a name: a lowercase letter followed by
/// lowercase letters, digits, and underscores.
pub fn isNameSegment(text: []const u8) bool {
    if (text.len == 0) return false;
    if (text[0] < 'a' or text[0] > 'z') return false;
    for (text[1..]) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '_';
        if (!ok) return false;
    }
    return true;
}

pub const max_post_name_len = 128;

/// Whether `name` is a post name that a client or an extension may use:
/// `namespace.name` with a namespace other than `jig`.
pub fn isPostName(name: []const u8) bool {
    if (name.len > max_post_name_len) return false;
    const dot = std.mem.findScalar(u8, name, '.') orelse return false;
    const namespace = name[0..dot];
    return isNameSegment(namespace) and isNameSegment(name[dot + 1 ..]) and !std.mem.eql(u8, namespace, "jig");
}

pub const default_level: Level = .medium;
pub const Action = Available;
pub const ActionOptions = actions.OptionsResult;
pub const Dialog = dialogs.Dialog;
pub const Available = actions.Available;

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
pub const Checked = union(enum) {
    /// Run the program with the supplied profile and environment.
    allow: struct {
        /// Path to the program.
        path: []const u8,
        /// Seatbelt profile.
        profile: []const u8 = "",
        /// Additional environment entries in NAME=value form.
        env: []const []const u8 = &.{},
    },
    /// Reason the command cannot run.
    deny: []const u8,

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

    /// A model offered by the core and its capabilities.
    pub const Choice = struct {
        /// `provider/name`.
        name: []const u8,
        /// Model capability category. Defaults to `chat`.
        kind: ModelKind = .chat,
        /// The levels that it supports, in order. Empty for a model
        /// without reasoning.
        levels: []const Level = &.{},
        /// Its prices. Null when they are unknown.
        cost: ?meter.Cost = null,
        /// True for the transcription model that voice prompts use.
        default: bool = false,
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
    call_id: []const u8,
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
    /// Whether UIs leave it out of their lists of agents. The agents below a
    /// hidden agent are hidden too.
    hidden: bool = false,

    pub fn deinit(self: Agent, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// An agent's turn state.
pub const AgentState = struct {
    /// When the current turn started, in Unix milliseconds. Null while the
    /// agent is idle.
    started_ms: ?i64 = null,
    /// How the last turn ended. Null while the agent runs, and before its
    /// first turn in this core.
    ended: ?Ended = null,
    /// What the agent does now, such as "Working". Null when it shows
    /// none.
    activity: ?Activity = null,
    /// The retry of a failed model request. Null when the agent does not
    /// retry.
    retry: ?Retry = null,
    /// The number of tool calls in its current turn, or in its last turn when
    /// it is idle. Calls made inside other calls are not counted.
    calls: u32 = 0,
    /// Unix milliseconds when the agent was last active. 0 when unknown.
    active_ms: i64 = 0,

    /// Outcome of the last turn.
    pub const Ended = struct {
        /// Final turn state.
        reason: Reason,
        /// When the turn ended, in Unix milliseconds.
        time: i64,
        /// The first error of the turn. Null when the turn had none.
        @"error": ?[]const u8 = null,

        /// Reason the turn ended.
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

/// An agent and its current turn state.
pub const AgentSnapshot = struct {
    /// Agent metadata.
    agent: Agent,
    /// Current turn state.
    state: AgentState = .{},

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
    call_id: []const u8 = "",
    /// Tool name that started this job.
    tool: []const u8,
    /// Optional icon name or raw SVG string for the tool that started this job.
    icon: ?[]const u8 = null,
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
    /// Rendered final result body once ended.
    result: Body = &.{},
    /// Unix milliseconds when the job ended, or null while running.
    ended_ms: ?i64 = null,

    /// Final job state.
    pub const Status = enum { completed, failed, stopped };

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
    /// Registered attachment providers available for prompt completion and resolution.
    attachment_providers: []const attachments.AttachmentProvider = &.{},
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
    /// Whether the result holds every agent in the tree with its turn state.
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
        /// One page of matching entries.
        search: SearchResult,
        /// The core accepted the prompt. It can still be queued.
        prompt_send,
        /// The core delivered the post to every target agent.
        post,
        /// The core processed the interrupt request.
        interrupt,
        /// The core applied the agent update.
        agent_update,
        /// Return value of an extension action or structured core action (see
        /// `CoreActionResult`) encoded as JSON, or null when the action returns nothing.
        action_run: Json,
        /// Dynamic parameter choices and defaults for an action parameter.
        action_options: ActionOptions,
        /// The content, or null when it cannot be read or no form of it has an
        /// accepted type.
        content_read: ?ContentResult,
        /// The core accepted the stop request. Track completion with `job_ended`.
        job_stop,
        /// The surface is absent.
        surface_remove,
        /// The client's views for the surface were recorded.
        surface_view,
        /// The core processed the dialog reply.
        dialog_reply,
        /// The core processed the UI action reply.
        action_reply,
        /// Verdict and optional profile for a shimmed command.
        sandbox_run: Checked,
        /// Outcome of a restart request: `restarting`, `reloaded`, `pending`
        /// (carrying the delay reason), or `cancelled`.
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
            /// To `attach`, `action_run`, and `content_read`: the client
            /// detached before the core could respond.
            detached,
            /// To `action_run`, `action_options`, `dialog_reply`, `action_reply`, and
            /// `surface_view`: the sender is not attached.
            not_attached,
            /// To `prompt_send`: the core had no room for the prompt.
            refused,
            /// To `agent_update`: no model with this name can be selected.
            unknown_model,
            /// To `prompt_send` and `agent_update`: no model can be used yet.
            no_model,
            /// To `restart`: the core cannot restart now, or the UI sent
            /// more before the response. To `post`: an agent's pending-post
            /// limit is full, the agent is stopping, or too many agents would run. To `agent_update` with
            /// `cwd`: the agent is not idle. To any method: the core cannot
            /// take it now, for example when it is out of memory.
            busy,
            /// To `restart`: this core cannot restart.
            restart_failed,
            /// To `action_run` and `action_options`: no action or dynamic
            /// parameter has this name, or it cannot run now. To `dialog_reply`:
            /// the dialog is not open. To `action_reply`: no action with this
            /// id waits for this connection.
            unknown_action,
            /// To `action_run` and `action_options`: the extension function
            /// raised an error or was interrupted.
            action_failed,
            /// To `subscribe`, `unsubscribe`, `replay`, `prompt_send`,
            /// `search`, `post`, `interrupt`, `action_run`, `action_options`,
            /// `agent_update` and `status`: no agent of the session has this id.
            unknown_agent,
            /// To `search`: a transcript cannot be read.
            search_failed,
            /// To `job_stop`: no job of this session has this id.
            unknown_job,
            /// The method is not offered here.
            unsupported,
            /// The params do not fit the method. To `agent_update`: `cwd`
            /// is not a directory. To `surface_remove`: `id` is empty. To
            /// `surface_view`: `surface` is empty, too many views, or a view has
            /// invalid dimensions. To `content_read`: no content has this ID, or
            /// `options` is too large. To `search`: `kinds` is empty, `text` is too
            /// long, `limit` is out of range, or `before` is not a cursor.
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
    /// Id of the first entry, inclusive. Null counts `limit` back from `to`.
    from: ?u32 = null,
    /// Id of the last entry, inclusive. Null replays through the last entry
    /// and any active turn.
    to: ?u32 = null,
    /// Target number of entries, counted forward when `from` is set. Null
    /// replays the whole range. A page is extended to whole steps so that tool
    /// results stay with their calls, and can end early when it is large.
    limit: ?u32 = null,
    /// Whether the replay includes the reply in progress and `tool_output`.
    /// The reply in progress comes as `reply_started`, its deltas, and its
    /// `tool_call` and `tool_progress` messages. Each finished reply comes as
    /// one `reply` in either case. For a client that subscribes to the agent,
    /// the subscription's `stream` applies instead.
    stream: bool = true,
};

/// Parameters for `search`. An entry matches when it passes every filter.
pub const SearchRequest = struct {
    /// Agent id (`<session id>/<n>`, or `<session id>` for the root). Null
    /// searches every agent of the session, including agents that ended.
    agent: ?[]const u8 = null,
    /// The kinds of entries to find. Null finds all of them.
    kinds: ?[]const Kind = null,
    /// Text that an entry must contain, as one phrase. ASCII letters match in
    /// either case. Empty matches every entry. At most `max_text_bytes` bytes.
    text: []const u8 = "",
    /// Finds only the calls and results of the tool with this name, such as
    /// `bash` or `agent.spawn`.
    tool: ?[]const u8 = null,
    /// Finds entries at or after this time, in Unix milliseconds.
    since: ?i64 = null,
    /// Finds entries before this time, in Unix milliseconds.
    until: ?i64 = null,
    /// The most hits to return, from 1 to `max_limit`.
    limit: u32 = 50,
    /// Cursor from an earlier result with the same filters, to get the next
    /// page.
    before: ?[]const u8 = null,

    pub const max_text_bytes = 1024;
    pub const max_limit = 500;

    /// The kind of a transcript entry.
    pub const Kind = enum {
        /// A prompt from the user.
        user_message,
        /// The text of a reply.
        reply,
        /// The reasoning text of a reply.
        thinking,
        /// A tool call, with the arguments as UIs show them.
        tool_call,
        /// The result of a tool call, as UIs show it.
        tool_result,
        /// Text whose sender is neither the user nor the model.
        post,
        /// A compaction. It has no text.
        compaction,
    };
};

/// Result of `search`.
pub const SearchResult = struct {
    /// The matches, latest first. An entry has a hit for each match in it.
    hits: []const Hit = &.{},
    /// Pass as `before` to get the next page, or null when no hits remain.
    cursor: ?[]const u8 = null,

    /// One match in an entry of a transcript.
    pub const Hit = struct {
        /// The id of the agent whose transcript holds the entry.
        agent: []const u8,
        /// The kind of the entry.
        kind: SearchRequest.Kind,
        /// When the session recorded the entry, in Unix milliseconds.
        time: i64,
        /// The tool call's id for `tool_call` and `tool_result`, or empty.
        call_id: []const u8 = "",
        /// The text around the match.
        snippet: Snippet = .{},
        /// The id of the entry. To show the history around it, request a
        /// `replay` whose range includes the id.
        id: u32,
    };

    /// An excerpt. `…` marks where `before` or `after` leaves text out.
    pub const Snippet = struct {
        /// Text before the match, on one line.
        before: []const u8 = "",
        /// The match as the entry spells it, or empty for a search without
        /// text.
        match: []const u8 = "",
        /// Text after the match, on one line.
        after: []const u8 = "",
    };
};

/// The messages that `subscribe` can select in `events`. Each has the name of
/// the message.
pub const Event = enum {
    user_message,
    reply_started,
    text_delta,
    thinking_delta,
    stream_discarded,
    reply_finished,
    reply,
    tool_call,
    tool_started,
    tool_output,
    tool_progress,
    tool_result,
    notice,
    compaction,
    post,
    display,
    surface_updated,
    surface_removed,
    session_updated,
    selection,
    models,
    usage,
    actions,
    attachment_providers,
    dialog_opened,
    dialog_closed,
    agent_started,
    agent_updated,
    agent_removed,
    job_started,
    job_ended,
    job_removed,
    vars,
    agent_vars,
    prompts_returned,

    /// The event of a message of kind `tag`. Null for a message that answers a
    /// request of the client or concerns its connection.
    pub fn of(tag: std.meta.Tag(Message)) ?Event {
        return switch (tag) {
            .response,
            .replay_started,
            .replay_ended,
            .messages_dropped,
            .ui_options,
            .restart_pending,
            .restarting,
            .action_run,
            .action_cancel,
            => null,
            inline else => |known| @field(Event, @tagName(known)),
        };
    }
};

/// Parameters for `subscribe`. Without `agent` and `events`, the client
/// receives every message of every agent.
pub const Subscription = struct {
    /// Agent id (`<session id>/<n>`, or `<session id>` for the root). Null
    /// subscribes to every agent of the session, including agents that start
    /// later.
    agent: ?[]const u8 = null,
    /// The messages to receive. Null receives all of them. Responses and
    /// `messages_dropped` always arrive, and a `replay` always sends the whole
    /// transcript. When several subscriptions of a connection cover a
    /// message, one that selects it is enough, and it arrives once.
    /// The core sends `reply` for a live reply only without `stream`.
    events: ?[]const Event = null,
    /// Whether the agent's replies come as `reply_started` and deltas, with
    /// `tool_output` and `tool_progress`. Otherwise each reply comes as one
    /// `reply` once the session records it, followed by its calls, and
    /// `tool_output` and `tool_progress` do not come. For an agent with a
    /// subscription, that subscription's `stream` applies.
    stream: bool = true,
};

/// The ids that a replayed page covers. A page can cover ids without an entry.
pub const ReplayPage = struct {
    /// The first id, or 0 when nothing comes before the page. Null when the
    /// page is empty.
    from: ?u32 = null,
    /// The last id. Null when the page is empty. The agent's active turn
    /// follows the page when `to` equals `last`.
    to: ?u32 = null,
    /// The agent's last id. Null when the agent has no history. Entries that
    /// are sent later have higher ids.
    last: ?u32 = null,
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
pub const RestartResult = union(enum) {
    /// The core is replacing itself with the binary on disk now.
    restarting,
    /// Reason the restart must wait for a safe point.
    pending: []const u8,
    /// A pending restart was cancelled, or none was pending.
    cancelled,
    /// Configuration and extensions were reloaded in place.
    reloaded,
};

/// Payload of `restart_pending`.
pub const RestartPending = union(enum) {
    /// No restart is pending.
    none,
    /// Reason the restart is waiting for a safe point.
    waiting: []const u8,
    /// Reason a forced restart is still waiting for live work to stop.
    forcing: []const u8,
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
    /// dialog, or the error of a failed turn. Empty when there is none.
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
        /// No agent runs and the root agent's last turn failed.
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
    session_id: []const u8 = "",
    /// Agent id.
    agent_id: []const u8 = "",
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

/// A user's prompt. A prompt that waits for the agent comes twice: first with
/// `queued` and its content, then without them when the agent takes it.
pub const Prompt = struct {
    /// Identifies the entry in the agent's transcript. Null when the core
    /// cannot send the entry again, and while the prompt waits.
    id: ?u32 = null,
    /// Identifies a message that waited in the agent's queue. Unique within a
    /// core. Null for a message that did not wait.
    queue_ref: ?u32 = null,
    /// Whether the prompt waits in the agent's queue. It is not part of the
    /// transcript yet.
    queued: bool = false,
    /// Prompt text. Null leaves the text and attachments of the message with
    /// the same `queue_ref` unchanged.
    text: ?[]const u8 = null,
    /// Per-occurrence attachment ranges referencing shared `payloads`.
    occurrences: []const attachments.AttachmentOccurrence = &.{},
    /// Captured attachment payloads referenced by `occurrences`.
    payloads: []const attachments.AttachmentPayload = &.{},
    /// When the session recorded the prompt, in Unix milliseconds. Null while
    /// the prompt waits.
    time: ?i64 = null,
};

/// The number of the agent `id` in its session's tree, in decimal. The
/// root agent's id is the session id, and its number is 0. Agent N's id is
/// the session id, then `/N`.
pub fn agentNumber(id: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, id, '/') orelse return "0";
    return id[slash + 1 ..];
}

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
    /// Begins a page of an agent's transcript. Sent after the response to
    /// `replay`. The page replaces the entries with the ids that it covers.
    /// When `to` equals `last`, it also replaces everything after them.
    replay_started: ReplayPage,
    /// Ends the page, with the same values as `replay_started`. To get the
    /// entries before or after it, request the ids below `from` or above `to`.
    replay_ended: ReplayPage,
    /// The core dropped messages for this client. The current state follows,
    /// as after `subscribe`. An attached UI also gets the session, its agents,
    /// surfaces, models, and variables, and must clear its published variables
    /// first. Transcripts are not sent: request a `replay` of each one shown.
    messages_dropped,
    /// A user's prompt, or a prompt that a hook added, entered the subscribed
    /// agent's transcript, live or in a replay. With `queued`, it waits in the
    /// agent's queue instead. The messages that wait are sent on `subscribe`
    /// and after `messages_dropped`, in queue order.
    user_message: Prompt,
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
    /// A finished reply. A replay sends each finished reply this way. A
    /// subscription without `stream` receives it in place of `reply_started`
    /// and its deltas. `time` is when the session recorded it. The reply's
    /// calls follow as `tool_call` messages.
    reply: struct {
        /// Identifies the entry in the agent's transcript. Null when the core
        /// cannot send the entry again.
        id: ?u32 = null,
        /// Reply timestamp in Unix milliseconds.
        time: i64,
        /// Complete reasoning text.
        thinking: []const u8,
        /// Complete reply text.
        text: []const u8,
    },
    /// The reply that `reply_started` began has ended. Sent once for each
    /// `reply_started`.
    reply_finished: struct {
        /// Identifies the reply in the agent's transcript. Null for a reply
        /// that failed, and when the core cannot send the reply again.
        id: ?u32 = null,
    },
    /// Tool call initiated by the model, with rendered display arguments.
    tool_call: struct {
        /// Identifies the entry in the agent's transcript. A reply's calls
        /// have the reply's id. Null while the reply streams, and when the
        /// core cannot send the entry again.
        id: ?u32 = null,
        /// Call id for subsequent updates and results.
        call_id: []const u8,
        /// The call that this call runs inside, such as a call that a Lua
        /// script makes. Null for a call that the agent's model makes.
        parent: ?[]const u8 = null,
        /// Namespaced tools use `namespace.tool` in calls and jobs.
        name: []const u8,
        /// Opaque UI icon name for this tool call, or null when unset.
        icon: ?[]const u8 = null,
        /// One short line after the name of the tool.
        summary: Block,
        /// Expanded call view as MIME-bundled parts. If empty, the open call displays `summary`.
        body: Body = &.{},
        /// True while the model is still streaming the call's arguments. Later
        /// `tool_call` messages with the same `call_id` and `streaming = true` update
        /// the partial summary in place, and a final `tool_call` with
        /// `streaming = false` replaces it once the arguments are complete.
        streaming: bool = false,
    },
    /// A call started to run. `started_ms` is the wall-clock time, in
    /// Unix milliseconds. A replay holds one entry per running call.
    tool_started: struct {
        /// Tool call id.
        call_id: []const u8,
        /// Start time in Unix milliseconds.
        started_ms: i64,
        /// Foreground calls offer `tool_stop` and, when supported, `tool_background`.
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
        /// Identifies the entry in the agent's transcript. Null when the core
        /// cannot send the entry again.
        id: ?u32 = null,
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
    /// to each subscriber. The core keeps the 16 latest notices that no
    /// attached UI received. Each client that subscribes receives them, until
    /// an attached UI does.
    notice: Notice,
    /// Conversation history was compacted.
    compaction: Compaction,
    /// A post that UIs display entered the subscribed agent's transcript, live
    /// or in a replay. With `queued`, it waits in the agent's queue instead, as
    /// for `user_message`.
    post: struct {
        /// Identifies the entry in the agent's transcript. Null when the core
        /// cannot send the entry again, and while the post waits.
        id: ?u32 = null,
        /// Identifies a message that waited in the agent's queue. Unique within
        /// a core. Null for a message that did not wait.
        queue_ref: ?u32 = null,
        /// Whether the post waits in the agent's queue. It is not part of the
        /// transcript yet.
        queued: bool = false,
        /// `namespace.name` from an extension or client, a name without a
        /// namespace from jig, or empty.
        name: []const u8 = "",
        /// Post text. Null leaves the name, the text, and the sender of the
        /// message with the same `queue_ref` unchanged.
        text: ?[]const u8 = null,
        /// The kind of sender.
        origin: PostOrigin = .jig,
        /// The id of the agent that posted it when `origin` is `agent`, or
        /// empty.
        from_agent: []const u8 = "",
        /// When the session recorded the post, in Unix milliseconds. Null while
        /// the post waits.
        time: ?i64 = null,
    },
    /// User-facing visual or rich content displayed inline in the transcript.
    /// Never enters model history.
    display: Display,
    /// A session surface was created or updated. Broadcast to all attached
    /// clients. Never enters model history.
    surface_updated: Surface,
    /// A session surface was removed or evicted. Broadcast to attached UIs
    /// and subscribers. Kept across outbox overflows when the core drops
    /// other updates.
    surface_removed: []const u8,
    /// The root agent's working directory changed. Each agent's own
    /// directory is in its `agent_updated`.
    session_updated: struct {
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
    /// when a price changes, and on `subscribe` and after `messages_dropped`.
    usage: UsageReport,
    /// Actions the subscribed agent can run now, replacing earlier ones.
    /// Sent on `subscribe`, after `messages_dropped`, and when they change. The
    /// actions of running calls are in `tool_started`.
    actions: []const Available,
    /// Registered attachment providers, replacing earlier ones when extensions reload.
    attachment_providers: []const attachments.AttachmentProvider,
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
    /// An agent's metadata or turn state changed. Sent to each subscriber.
    /// The update that starts a turn comes before the turn's `user_message`.
    agent_updated: AgentSnapshot,
    /// The agent with this id left the session, and its jobs with it. Sent to
    /// each subscriber. Its id is never used again. Kept across
    /// outbox overflows when the core drops other updates.
    agent_removed: []const u8,
    /// Replace the entire job record by ID. During recovery, the core also
    /// sends completed jobs.
    job_started: Job,
    /// A background job ended. Sent to each subscriber.
    job_ended: struct {
        /// Background job id.
        id: []const u8,
        /// Final job state.
        status: Job.Status,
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
    /// Values that extensions published for the subscribed agent, by name,
    /// encoded like `vars`. The agent's value takes precedence over the
    /// session's value with the same name. All of them are sent on
    /// `subscribe` and after `messages_dropped` when the agent has any, and each change
    /// after that.
    agent_vars: Json,
    /// An interrupt took prompts off the subscribed agent's queue. `text`
    /// joins the user's prompts among them in queue order with blank lines, and
    /// `attachments` holds their submitted attachment descriptors with rebased
    /// byte ranges. An empty `queue_refs` returns prompts from interrupts that
    /// no attached UI received. Each client that subscribes receives them,
    /// until an attached UI does.
    prompts_returned: struct {
        /// The `queue_ref` of each prompt that left the queue.
        queue_refs: []const u32 = &.{},
        /// Returned user prompts separated by blank lines.
        text: []const u8,
        /// Attachments from the returned prompts with rebased byte ranges.
        attachments: []const attachments.PromptAttachment = &.{},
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
    /// Omit or set to null for success without a return value.
    outcome: ?Outcome = null,

    /// A UI action returns a JSON value or an error message.
    pub const Outcome = union(enum) {
        /// JSON return value, including null.
        result: Json,
        /// Failure message.
        @"error": []const u8,
    };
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
        /// The core selects the MIME type for each part from `accept`.
        /// If none match, the core supplies `text/plain`. Images keep their captions.
        attach: struct {
            /// Required on the wire. Must match the core's protocol version.
            version: u32,
            /// UI name for routing action requests.
            name: []const u8 = "",
            /// Default UI options before attach hooks run.
            options: Json = .{},
            /// Actions this UI can execute.
            actions: []const []const u8 = &.{},
            /// Supported MIME types and patterns in order of preference. A type
            /// that is listed exactly precedes one that a pattern matches.
            accept: []const []const u8 = &.{},
            /// Dotted option paths where arbitrary keys are valid. The first default entry defines the value shape.
            option_maps: []const []const u8 = &.{},
        },
        /// When the sender is attached, the response is the last message
        /// the core sends to it.
        detach,
        /// Subscribes the sender to live events for one live agent or for
        /// every agent: their actions and future transcript messages. Does not
        /// replay past history (use `replay` for that). A client with a
        /// subscription is a subscriber and receives session-wide messages
        /// once. A client that is not attached first receives the agent's start
        /// and turn state, and the start of each agent below it. A connection
        /// has one subscription for each agent and one for every agent.
        /// Subscribing again replaces `events` and `stream`. An agent's id is
        /// `<session id>/<n>`, or `<session id>` alone for the root.
        subscribe: Subscription,
        /// Ends the subscription to the agent with this id, or the one to
        /// every agent when null. The sender's other subscriptions stay.
        unsubscribe: ?[]const u8,
        /// Replays an agent's past transcript messages, framed by
        /// `replay_started` and `replay_ended`. When `before` is null, replays the
        /// latest history (all of it if `limit` is null) and any active turn. Send
        /// `subscribe` before `replay` so the client misses no live events
        /// between the snapshot and the subscription.
        replay: ReplayRequest,
        /// Finds entries in the transcripts of this session's agents. It finds
        /// only entries that UIs show.
        search: SearchRequest,
        /// The user submitted a prompt to the agent with this id. An agent
        /// without a turn starts one with its history. When `interrupt` is
        /// true and the agent is busy, interrupts the current step without a
        /// notice and sends the prompt immediately in the same turn.
        /// Images in `attachments` go to the model when the model reads images.
        /// Otherwise the model gets a note in their place.
        prompt_send: struct {
            /// Target agent id.
            agent: []const u8,
            /// Prompt text. May be empty when `audio` or `attachments` are provided.
            text: []const u8 = "",
            /// Ordered prompt attachments (images, pastes, or accepted references).
            attachments: []const attachments.PromptAttachment = &.{},
            /// Optional audio recording to transcribe into prompt text.
            /// When present, the core transcribes the audio and submits the
            /// resulting text with `medium` set to `voice`.
            audio: ?ui_content.Audio = null,
            /// How the user produced the prompt. Defaults to `text`.
            medium: PromptMedium = .text,
            /// Interrupt the current step before delivery. Defaults to false.
            interrupt: bool = false,
        },
        /// Delivers a post to each agent in `agents`. The post's origin is
        /// `client`. The model receives `text` in `<message>` tags, not as a
        /// prompt from the user. After the user interrupts or stops an agent,
        /// the post waits for the user's next prompt. Refused as a whole,
        /// delivering to no agent, when any agent cannot take it.
        post: struct {
            /// Target agent ids (at most 64, without duplicates).
            agents: []const []const u8,
            /// `namespace.name`, or empty. The namespace `jig` is reserved.
            name: []const u8 = "",
            /// Post text, or empty for a name/data-only post.
            text: []const u8 = "",
            /// Optional structured JSON payload.
            data: Json = .{},
            /// Who receives `text`. Defaults to `both`. Only valid with `text`.
            visibility: ?PostVisibility = null,
            /// Defaults to `queue` when the model receives `text`, and to
            /// `defer` otherwise. Only a post whose text the model receives
            /// may set it.
            delivery: ?PostDelivery = null,
        },
        /// Ends the turn of the agent with this id. The root agent's id is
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
        /// `tool_stop`, runs on the running call `call_id` and fails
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
        /// Resolves dynamic choices and defaults for one parameter of an
        /// extension action, given arguments collected so far.
        action_options: struct {
            /// Target agent id.
            agent: []const u8,
            /// Action name.
            name: []const u8,
            /// Parameter name.
            param: []const u8,
            /// JSON arguments collected for earlier parameters.
            args: Json = .{},
        },
        /// Requests the content of a part with `deferred`, in a type that the
        /// sender's `attach.accept` matches. The core converts the source with
        /// the converters of extensions if needed. Does not require `attach`.
        content_read: struct {
            /// The part's `deferred.id`.
            id: []const u8,
            /// JSON options for converters, up to 16 KiB.
            options: Json = .{},
        },
        /// Stops the running background job with this `<session>/<n>` id.
        job_stop: []const u8,
        /// Removes the session surface with this id if present. Broadcasts
        /// `surface_removed` to attached clients and journals the removal for
        /// persisted surfaces. Idempotent when no surface has it.
        surface_remove: []const u8,
        /// Reports the calling attached UI's active views of `surface`.
        /// Replaces any earlier views reported by this connection for
        /// `surface`. Pass an empty `views` slice when no view displays it.
        surface_view: struct {
            /// Target surface id.
            surface: []const u8,
            /// Active views displaying this surface on this client.
            views: []const SurfaceView = &.{},
        },
        /// The user answered or cancelled an open dialog.
        dialog_reply: dialogs.Reply,
        /// Completes the UI action with this id. Omit `outcome` or set it to
        /// null for success without a value.
        action_reply: ActionReply,
        /// Shim authorization request for a sandboxed command. May block
        /// waiting for user confirmation.
        sandbox_run: SandboxRun,
        /// Reloads in place when unchanged, or replaces the core process with
        /// the binary on disk while keeping the session. Any client may send
        /// it. At a safe point, returns `restarting` and execs right away;
        /// otherwise latches the restart (`pending`), interrupts live work when
        /// `mode` is `"force"`, or cancels a latched wait when `mode` is
        /// `"cancel"`.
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

pub fn dottedToolName(arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]const u8 {
    const i = std.mem.find(u8, name, "__") orelse return name;
    return arena.print("{s}.{s}", .{ name[0..i], name[i + 2 ..] });
}

pub fn dottedToolNameBuf(buf: []u8, name: []const u8) []const u8 {
    const i = std.mem.find(u8, name, "__") orelse return name;
    return std.mem.print(buf, "{s}.{s}", .{ name[0..i], name[i + 2 ..] }) catch name;
}

pub fn internalToolName(arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]const u8 {
    const i = std.mem.findScalar(u8, name, '.') orelse return name;
    return arena.print("{s}__{s}", .{ name[0..i], name[i + 1 ..] });
}

test "tool names round trip across the Lua boundary" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "read", "read" },
        .{ "my_docs__find-all", "my_docs.find-all" },
        .{ "docs___list", "docs._list" },
        .{ "docs__find__all", "docs.find__all" },
    }) |pair| {
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings(pair[1], try dottedToolName(arena.allocator(), pair[0]));
        try testing.expectEqualStrings(pair[1], dottedToolNameBuf(&buf, pair[0]));
        try testing.expectEqualStrings(pair[0], try internalToolName(arena.allocator(), pair[1]));
    }
}

pub fn showToolNames(gpa: std.mem.Allocator, message: *Message) void {
    switch (message.*) {
        .tool_call => |*call| showToolName(gpa, &call.name),
        .job_started => |*job| showToolName(gpa, &job.tool),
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

fn showToolName(gpa: std.mem.Allocator, name: *[]const u8) void {
    const shown = dottedToolName(gpa, name.*) catch return;
    if (shown.ptr == name.*.ptr) return;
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

/// Whether `query` matches `canonical_id`. Accepts a canonical id,
/// `<session id>/0` for the root, or `/N` shorthand for `<session id>/N`
/// (`/0` for the root). Returns false when `query` is empty.
pub fn matchesAgentId(canonical_id: []const u8, query: []const u8) bool {
    if (query.len == 0) return false;
    if (query[0] == '/') {
        if (std.mem.eql(u8, query, "/0")) {
            return std.mem.findScalar(u8, canonical_id, '/') == null;
        }
        return canonical_id.len > query.len and
            std.mem.endsWith(u8, canonical_id, query) and
            std.mem.findScalar(u8, canonical_id[0 .. canonical_id.len - query.len], '/') == null;
    }
    return std.mem.eql(u8, canonical_id, bareId(query));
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

test "a namespaced tool's protocol name has a dot in place of its first double underscore" {
    const cases = [_][2][]const u8{
        .{ "a__b", "a.b" },
        .{ "a__b__c", "a.b__c" },
        .{ "plain", "plain" },
        .{ "__x", ".x" },
    };
    for (cases) |case| {
        var shown: []const u8 = try testing.allocator.dupe(u8, case[0]);
        showToolName(testing.allocator, &shown);
        defer testing.allocator.free(shown);
        try testing.expectEqualStrings(case[1], shown);
    }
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

test "an agent snapshot pairs metadata with turn state" {
    const snapshot: AgentSnapshot = .{
        .agent = .{ .id = "s/1", .parent = "s", .call_id = "c", .name = "n", .title = "t", .cwd = "/w" },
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
        \\{"agent":{"id":"s/1","parent":"s","call_id":"c","name":"n","title":"t","cwd":"/w","model":"","hidden":false},
    ++
        \\"state":{
    ++
        \\"ended":{"reason":"failed","time":7,"error":"boom"},"activity":{"text":"Reading"},"calls":2,"active_ms":0}}
    , text);

    const parsed = try std.json.parseFromSlice(AgentSnapshot, testing.allocator, text, .{});
    defer parsed.deinit();
    try testing.expectEqualDeep(snapshot, parsed.value);
}

test "matchesAgentId matches canonical ids, /0, <session>/0, and /N shorthand" {
    try testing.expect(matchesAgentId("sess", "sess"));
    try testing.expect(matchesAgentId("sess", "sess/0"));
    try testing.expect(matchesAgentId("sess", "/0"));
    try testing.expect(!matchesAgentId("sess", ""));
    try testing.expect(!matchesAgentId("sess", "0"));
    try testing.expect(!matchesAgentId("sess", "/1"));
    try testing.expect(!matchesAgentId("sess", "other"));

    try testing.expect(matchesAgentId("sess/1", "sess/1"));
    try testing.expect(matchesAgentId("sess/1", "/1"));
    try testing.expect(!matchesAgentId("sess/1", "/0"));
    try testing.expect(!matchesAgentId("sess/1", "sess/0"));
    try testing.expect(!matchesAgentId("sess/1", "1"));
    try testing.expect(!matchesAgentId("sess/1", "/"));
    try testing.expect(!matchesAgentId("sess/1", "/01"));
    try testing.expect(!matchesAgentId("sess/11", "/1"));
    try testing.expect(!matchesAgentId("sess/1", "other/1"));
}
