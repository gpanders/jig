//! Protocol messages between core and UI: UI requests, core responses and
//! core notifications.

const std = @import("std");

const models = @import("models.zig");
const tools = @import("tools.zig");
const provider = @import("provider.zig");
const dialogs = @import("ui/dialog.zig");
const actions = @import("ui/actions.zig");
const sessions = @import("sessions.zig");

/// Picked by the UI. The response to a request carries the same id.
pub const RequestId = u32;

/// The version of this protocol. A core and a UI must have the same one.
pub const version: u32 = 1;

/// How many requests the core holds before it reads them. A UI keeps at most
/// `inbox_capacity - 1` requests without a response, so a request is never
/// refused for room and `detach` always fits.
pub const inbox_capacity = 16;

/// Messages sent from the core to a UI.
pub const core = struct {
    pub const Notice = struct {
        kind: Kind,
        text: []const u8,

        pub const Kind = enum { err, interrupted, info };
    };

    pub const Block = @import("ui/content.zig").Block;
    pub const Content = @import("ui/content.zig").Content;
    pub const Usage = provider.Usage;
    pub const Used = models.Used;

    /// Usage for one provider request and cumulative session totals. UIs price
    /// them using each model's `cost`.
    pub const UsageReport = struct {
        /// The model of the request, as `provider/name`.
        model: []const u8,
        request: Usage,
        /// By model, also those of subagents.
        session: Used,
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
    pub const Status = union(enum) {
        idle,
        working: Activity,
        blocked: Reason,

        pub const Reason = enum {
            permission,
            question,
            auth,
        };

        pub fn deinit(self: Status, gpa: std.mem.Allocator) void {
            switch (self) {
                .working => |activity| gpa.free(activity.text),
                .idle, .blocked => {},
            }
        }
    };

    /// Rendered content for one named UI widget: rows of segments laid out
    /// across the row.
    pub const Widget = struct {
        name: []const u8,
        rows: []const []const Block = &.{},

        /// Copies `name` and `rows`.
        pub fn init(gpa: std.mem.Allocator, name: []const u8, rows: []const []const Content) std.mem.Allocator.Error!Widget {
            const copy = try gpa.alloc([]const Block, rows.len);
            var made: usize = 0;
            errdefer {
                for (copy[0..made]) |row| freeRow(gpa, row);
                gpa.free(copy);
            }
            for (rows) |row| {
                const segments = try gpa.alloc(Block, row.len);
                var done: usize = 0;
                errdefer {
                    for (segments[0..done]) |segment| segment.deinit(gpa);
                    gpa.free(segments);
                }
                for (row) |segment| {
                    segments[done] = try .init(gpa, segment);
                    done += 1;
                }
                copy[made] = segments;
                made += 1;
            }
            return .{ .name = try gpa.dupe(u8, name), .rows = copy };
        }

        /// A copy that `gpa` owns.
        pub fn dupe(self: Widget, gpa: std.mem.Allocator) std.mem.Allocator.Error!Widget {
            const copy = try gpa.alloc([]const Block, self.rows.len);
            var made: usize = 0;
            errdefer {
                for (copy[0..made]) |row| freeRow(gpa, row);
                gpa.free(copy);
            }
            for (self.rows) |row| {
                const segments = try gpa.alloc(Block, row.len);
                var done: usize = 0;
                errdefer {
                    for (segments[0..done]) |segment| segment.deinit(gpa);
                    gpa.free(segments);
                }
                for (row) |segment| {
                    segments[done] = try segment.dupe(gpa);
                    done += 1;
                }
                copy[made] = segments;
                made += 1;
            }
            return .{ .name = try gpa.dupe(u8, self.name), .rows = copy };
        }

        pub fn deinit(self: Widget, gpa: std.mem.Allocator) void {
            gpa.free(self.name);
            for (self.rows) |row| freeRow(gpa, row);
            gpa.free(self.rows);
        }

        fn freeRow(gpa: std.mem.Allocator, row: []const Block) void {
            for (row) |segment| segment.deinit(gpa);
            gpa.free(row);
        }
    };

    pub const Level = models.Level;
    pub const Action = tools.Action;
    pub const Dialog = dialogs.Dialog;
    pub const SessionSummary = sessions.Summary;
    /// An action of the core that can run now.
    pub const Available = @import("ui/actions.zig").Available;
    pub const UiAction = @import("ui/actions.zig").UiAction;

    /// A key binding entry sent to a UI.
    pub const Binding = struct {
        /// Identifier sent back in `press`.
        id: u32,
        /// In its one spelling, such as `ctrl+shift+r`.
        key: []const u8,
        /// The name of an action. Empty for a function of an extension,
        /// which the core runs.
        action: []const u8,
        /// Action arguments as JSON, or empty.
        args: []const u8 = "",
    };

    /// The model that answers the next request.
    pub const Selection = struct {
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
        /// The id of the session file. Empty when the core keeps none.
        id: []const u8 = "",
        /// `provider/name`. Empty until a model can be used; a `selection`
        /// tells when one is.
        model: []const u8,
        /// How much the model reasons. Null for a model without reasoning.
        level: ?Level = null,
        cwd: []const u8,
        /// The home directory of the user. Null when it is unknown.
        home: ?[]const u8 = null,
        /// The models that can be selected, in the order to cycle through them.
        models: []const Choice = &.{},
        /// The options of the UI as JSON, after the `ui_attach` hooks. Empty
        /// when the UI gave none.
        options: []const u8 = "",
        /// The process ID of the core. Zero when it is unknown.
        pid: u32 = 0,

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
            if (self.home) |home| gpa.free(home);
            gpa.free(self.options);
            for (self.models) |choice| {
                gpa.free(choice.name);
                gpa.free(choice.levels);
            }
            gpa.free(self.models);
        }
    };

    /// Response to a single UI request: result or error. The core answers each
    /// request once in arrival order; UIs match responses by `id`.
    pub const Response = struct {
        id: RequestId,
        outcome: Outcome,

        pub const Outcome = union(enum) {
            result: Result,
            err: Error,
        };

        /// Per-method result payload. Void variants confirm completion (for
        /// `submit`, that the prompt is queued behind earlier prompts).
        pub const Result = union(std.meta.Tag(ui.Request.Method)) {
            /// Initial core state returned on attach.
            attach: Session,
            detach,
            submit,
            interrupt,
            set_model,
            set_thinking,
            press,
            run_action,
            dialog_reply,
            list_sessions: []const SessionSummary,
            new_session,
            switch_session,
            /// Verdict and optional profile for a shimmed command.
            sandbox_run: Checked,
            /// The new core takes the place of this one next.
            restart,
            /// The core ends after it.
            stop,

            /// The result of a method that returns nothing.
            pub fn done(method: std.meta.Tag(ui.Request.Method)) Result {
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
                /// To `attach`: another UI is attached.
                already_attached,
                /// To `attach`: the UI has another protocol version than the core.
                incompatible,
                /// To `attach`: the UI detached before the attach was done.
                detached,
                /// To `press` and `dialog_reply`: the sender is not attached.
                not_attached,
                /// To `restart` and `stop`: the sender is not the primary UI of the
                /// session, the UI that is attached.
                not_primary,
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
                /// To `list_sessions`, `new_session`, or `switch_session`: the session operation failed.
                session_failed,
                /// To `press`: the binding is gone, or its action cannot run
                /// now. To `dialog_reply`: the dialog is not open.
                unknown_action,
                /// The method is not offered here.
                unsupported,
                /// The UI could not read the result. The core never sends it.
                unreadable,
            };
        };

        pub fn deinit(self: Response, gpa: std.mem.Allocator) void {
            switch (self.outcome) {
                .result => |result| switch (result) {
                    .attach => |session| session.deinit(gpa),
                    .list_sessions => |list| sessions.freeSummaries(gpa, list),
                    .sandbox_run => |checked| checked.deinit(gpa),
                    else => {},
                },
                .err => |err| gpa.free(err.message),
            }
        }
    };

    pub const Message = union(enum) {
        response: Response,
        /// Begins a state replay: prior conversation notifications, any active
        /// run, queued prompts and `agent_start` if running. UIs clear existing
        /// transcript and queue state on receipt.
        replay_start,
        replay_end,
        /// Sent when the UI fell behind and messages were dropped. Followed by full
        /// core state and a replay.
        resync,
        /// User prompt replayed from the session.
        user_message: []const u8,
        /// Pending prompt in queue order, sent during replay.
        queued_prompt: []const u8,
        text_delta: []const u8,
        thinking_delta: []const u8,
        /// Discards trailing streamed bytes from a failed attempt that is about
        /// to be retried.
        stream_discard: struct { text: u64, thinking: u64 },
        /// Tool call initiated by the model, with rendered display arguments.
        tool_call: struct {
            id: []const u8,
            /// The call of a subagent whose run made this call. Null for a
            /// call of the conversation with the user.
            parent: ?[]const u8 = null,
            name: []const u8,
            /// One short line after the name of the tool.
            summary: Block,
            /// Expanded call view. If empty, the open call displays `summary`.
            expanded: Block = .{},
        },
        /// A call started to run. `started_ms` is the wall-clock time, in
        /// Unix milliseconds. `actions` are the actions of the call, named
        /// `tool.action`.
        tool_start: struct { call_id: []const u8, started_ms: i64, actions: []const Action },
        /// Text that a running call printed, which follows the text of the
        /// earlier `tool_output` of the call. It ends at the end of a line.
        /// A UI can drop it, since `tool_result` takes its place. A replay
        /// has none.
        tool_output: struct { call_id: []const u8, text: []const u8 },
        /// Completed tool call. `summary` is the collapsed one-line label;
        /// `expanded` is the body shown when open.
        tool_result: struct { call_id: []const u8, is_error: bool, summary: Block, expanded: Block },
        notice: Notice,
        /// Something happened that the model hears as an event, not as a prompt.
        event: struct { source: []const u8, text: []const u8 },
        /// The active session ID and working directory changed (after `new_session` or `switch_session`).
        /// `id` is empty when the session is unrecorded.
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
        /// The key bindings, oldest first, which take the place of the ones
        /// before. Of the bindings of a key, the newest one whose action can
        /// run now handles it. Sent after the response to `attach` and when
        /// they change.
        bindings: []const Binding,
        /// The actions of the core that can run now, which take the place of
        /// the ones before. Sent after the response to `attach` and when they
        /// change.
        actions: []const Available,
        /// A semantic dialog opens and requests one reply from the user.
        dialog_open: Dialog,
        /// A dialog closes. A UI ignores an id that is not open.
        dialog_close: u32,
        /// Replaces a named widget's content. UIs ignore unknown widget names.
        widget: Widget,
        /// Current core status. Sent on change and after the `attach` response.
        status: Status,
        /// The first queued prompt started running.
        prompt_start,
        /// An interrupt took the first `count` queued prompts off the queue. `text`
        /// joins them in queue order with blank lines. A `count` of 0 after an
        /// attach returns the prompts of an interrupt while no UI was attached.
        prompts_returned: struct { count: usize, text: []const u8 },
        /// The agent picked work up. Sent when a run starts, not when a prompt
        /// was submitted, so queued prompts do not flicker the UI.
        agent_start,
        /// Nothing is queued any more.
        agent_end,

        pub fn deinit(self: Message, gpa: std.mem.Allocator) void {
            switch (self) {
                .response => |response| response.deinit(gpa),
                .user_message, .queued_prompt => |text| gpa.free(text),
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
                    call.expanded.deinit(gpa);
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
                    result.expanded.deinit(gpa);
                },
                .notice => |notice| gpa.free(notice.text),
                .event => |event| {
                    gpa.free(event.source);
                    gpa.free(event.text);
                },
                .selection => |selection| gpa.free(selection.model),
                .models => |list| {
                    for (list) |choice| {
                        gpa.free(choice.name);
                        gpa.free(choice.levels);
                    }
                    gpa.free(list);
                },
                .widget => |widget| widget.deinit(gpa),
                .status => |status| status.deinit(gpa),
                .dialog_open => |dialog| dialog.deinit(gpa),
                .dialog_close => {},
                .bindings => |bindings| {
                    for (bindings) |binding| {
                        gpa.free(binding.key);
                        gpa.free(binding.action);
                        gpa.free(binding.args);
                    }
                    gpa.free(bindings);
                },
                .actions => |available| actions.freeList(gpa, available),
                .prompts_returned => |returned| gpa.free(returned.text),
                .usage => |report| {
                    gpa.free(report.model);
                    var session = report.session;
                    models.freeUsed(gpa, &session);
                },
                .replay_start, .replay_end, .resync, .stream_discard, .prompt_start, .agent_start, .agent_end => {},
            }
        }
    };
};

/// Requests sent from a UI to the core.
pub const ui = struct {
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

    pub const Request = struct {
        id: RequestId,
        /// Where the response goes: the connection that sent the request.
        from: Sink(core.Message, .blocking),
        method: Method,

        pub const Method = union(enum) {
            /// The core sends its messages to the sender from now on. `version`
            /// is the protocol version of the UI. With `replay`, the core
            /// sends a replay after the response. `name` names the UI.
            /// `options` are its default options as JSON, which `ui_attach`
            /// hooks change. `actions` are the actions that it runs itself,
            /// with their default keys, which the core binds to `name:action`.
            /// The request owns its strings and slices.
            attach: struct {
                version: u32 = version,
                replay: bool = false,
                name: []const u8 = "",
                options: []const u8 = "",
                actions: []const core.UiAction = &.{},
            },
            /// When the sender is attached, the response is the last message
            /// the core sends to it.
            detach,
            /// The user submitted a prompt.
            submit: []const u8,
            /// The user wants the running prompt to stop and the queued prompts back.
            interrupt,
            /// Selects the model with this name, `provider/name` or the name
            /// alone when one provider has it, at the level nearest to the one
            /// the user asked for.
            set_model: []const u8,
            /// Requested reasoning level. Clamped to the nearest supported
            /// level and remembered across model switches.
            set_thinking: core.Level,
            /// The user pressed the key of the binding with this id, whose
            /// action the core runs.
            press: u32,
            /// Runs a named core, tool, or extension action with optional JSON arguments.
            run_action: struct { name: []const u8, args_json: []const u8 = "" },
            /// The user answered or cancelled an open dialog.
            dialog_reply: dialogs.Reply,
            /// Lists saved sessions for the current directory or all directories.
            list_sessions: struct { all: bool = false },
            /// Starts a fresh session in-process.
            new_session,
            /// Switches to an existing saved session in-process.
            switch_session: struct { id: []const u8, cwd: []const u8 = "" },
            /// Shim authorization request for a sandboxed command. May block
            /// waiting for user confirmation.
            sandbox_run: SandboxRun,
            /// Replaces the core process with the binary on disk while keeping
            /// the session. Allowed only from the primary UI. The UI sends no
            /// further requests until the response, detaches on success, then
            /// re-attaches on the same connection. The next attach response
            /// comes from the new core (or the old core with a notice on
            /// failure).
            restart,
            /// Ends the session of the sender. Only the primary UI of the
            /// session may send it. The core ends with its one session.
            stop,
        };

        pub fn deinit(self: Request, gpa: std.mem.Allocator) void {
            switch (self.method) {
                .submit,
                .set_model,
                => |text| gpa.free(text),
                .dialog_reply => |reply| reply.deinit(gpa),
                .run_action => |action| {
                    gpa.free(action.name);
                    gpa.free(action.args_json);
                },
                .switch_session => |target| {
                    gpa.free(target.id);
                    gpa.free(target.cwd);
                },
                .sandbox_run => |check| {
                    gpa.free(check.command);
                    for (check.args) |arg| gpa.free(arg);
                    gpa.free(check.args);
                    gpa.free(check.cwd);
                },
                .attach => |attach| {
                    gpa.free(attach.name);
                    gpa.free(attach.options);
                    @import("ui/actions.zig").freeUiActions(gpa, attach.actions);
                },
                .detach,
                .interrupt,
                .set_thinking,
                .restart,
                .stop,
                .press,
                .list_sessions,
                .new_session,
                => {},
            }
        }
    };
};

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
