//! The messages that the core and a UI send each other: requests from a UI,
//! and responses and notifications from the core.

const std = @import("std");

/// Picked by the UI. The response to a request carries the same id.
pub const RequestId = u32;

/// The version of this protocol. A core and a UI must have the same one.
pub const version: u32 = 2;

/// How many requests the core holds before it reads them. A UI keeps at most
/// `inbox_capacity - 1` requests without a response, so a request is never
/// refused for room and `detach` always fits.
pub const inbox_capacity = 16;

/// What the core sends to a UI.
pub const core = struct {
    pub const Notice = struct {
        kind: Kind,
        text: []const u8,

        pub const Kind = enum { err, interrupted, info };
    };

    pub const Block = @import("ui/content.zig").Block;
    pub const Content = @import("ui/content.zig").Content;
    pub const Usage = @import("provider.zig").Usage;
    pub const Used = @import("models.zig").Used;

    /// What one provider request used, and what the session used so far.
    /// A UI prices them with the `cost` of the models.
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

    /// What the core does now, such as "Working" during a run.
    pub const Activity = struct {
        text: []const u8,
        /// In percent, when it is known.
        progress: ?u8 = null,
    };

    /// What one named element of a UI shows: rows, and in each row the
    /// segments that the UI lays out across it.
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

    pub const Level = @import("models.zig").Level;
    pub const Action = @import("tools.zig").Action;
    pub const Overlay = @import("ui/overlay.zig").Overlay;
    /// An action of the core that can run now.
    pub const Available = @import("ui/actions.zig").Available;
    pub const UiAction = @import("ui/actions.zig").UiAction;

    /// A key and what it does.
    pub const Binding = struct {
        /// What a UI sends in `press`.
        id: u32,
        /// In its one spelling, such as `ctrl+shift+r`.
        key: []const u8,
        /// The name of an action. Empty for a function of an extension,
        /// which the core runs.
        action: []const u8,
    };

    /// The model that answers the next request.
    pub const Selection = struct {
        model: []const u8,
        /// How much the model reasons. Null for a model without reasoning.
        level: ?Level,
    };

    /// Whether a command that has its own rules in the sandbox runs, and how.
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
        /// The models that can be selected, in the order to cycle through them.
        models: []const Choice = &.{},
        /// The options of the UI as JSON, after the `ui_attach` hooks. Empty
        /// when the UI gave none.
        options: []const u8 = "",
        /// The file that the core writes its problems to. Empty when they go
        /// to the standard error that the core started with.
        log: []const u8 = "",
        /// The process ID of the core. Zero when it is unknown.
        pid: u32 = 0,

        pub const Choice = struct {
            /// `provider/name`.
            name: []const u8,
            /// The levels that it supports, in order. Empty for a model
            /// without reasoning.
            levels: []const Level = &.{},
            /// Its prices. Null when they are unknown.
            cost: ?@import("models.zig").Cost = null,
        };

        pub fn deinit(self: Session, gpa: std.mem.Allocator) void {
            gpa.free(self.id);
            gpa.free(self.model);
            gpa.free(self.cwd);
            gpa.free(self.options);
            gpa.free(self.log);
            for (self.models) |choice| {
                gpa.free(choice.name);
                gpa.free(choice.levels);
            }
            gpa.free(self.models);
        }
    };

    /// The answer to one request: what its method returns, or why it
    /// failed. The core answers each request once, in the order it received
    /// them. A UI matches a response to its request by the id.
    pub const Response = struct {
        id: RequestId,
        outcome: Outcome,

        pub const Outcome = union(enum) {
            result: Result,
            err: Error,
        };

        /// What each method returns, by the method. A method that returns
        /// nothing answers that it was done: for `submit`, that the prompt
        /// waits to run after the prompts queued before it.
        pub const Result = union(std.meta.Tag(ui.Request.Method)) {
            /// What the core works with.
            attach: Session,
            detach,
            submit,
            interrupt,
            set_model,
            set_thinking,
            press,
            overlay_event,
            pick_model,
            /// Whether the command runs, and how.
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
                /// To `press`, `overlay_event` and `pick_model`: the sender is
                /// not attached.
                not_attached,
                /// To `restart` and `stop`: the sender is not the primary UI of the
                /// session, the first UI that attached to it and is still
                /// attached.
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
                /// To `press`: the binding is gone, or its action cannot run
                /// now. To `overlay_event`: the overlay is not open.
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
                    .sandbox_run => |checked| checked.deinit(gpa),
                    else => {},
                },
                .err => |err| gpa.free(err.message),
            }
        }
    };

    pub const Message = union(enum) {
        response: Response,
        /// A replay follows: the conversation so far, as the notifications
        /// that showed it the first time, also the run that goes on now, then
        /// the prompts that wait, and `agent_start` while a run goes on. A UI
        /// clears what it shows of the conversation and of the queue.
        replay_start,
        replay_end,
        /// A prompt of the user, in a replay.
        user_message: []const u8,
        /// A prompt that waits to run, in a replay, in queue order.
        queued_prompt: []const u8,
        text_delta: []const u8,
        thinking_delta: []const u8,
        /// A call the model made: the name of the tool, and its arguments as
        /// a UI shows them.
        tool_call: struct {
            id: []const u8,
            /// The call of a subagent whose run made this call. Null for a
            /// call of the conversation with the user.
            parent: ?[]const u8 = null,
            name: []const u8,
            /// One short line after the name of the tool.
            summary: Block,
            /// What a UI shows once the call is open. When it is empty, the
            /// open call shows the whole summary.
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
        /// A finished call. `summary` is one short line that a UI shows
        /// beside the call; `expanded` is what it shows once the call is open.
        tool_result: struct { call_id: []const u8, is_error: bool, summary: Block, expanded: Block },
        notice: Notice,
        /// Something happened that the model hears as an event, not as a prompt.
        event: struct { source: []const u8, text: []const u8 },
        /// The model or the reasoning level changed. Requests that already
        /// run keep the selection they started with. Arrives before the
        /// response to the request that changed it.
        selection: Selection,
        /// The models that can be selected changed. They take the place of
        /// the `models` of the session.
        models: []const Session.Choice,
        /// A provider request ended and reported what it used. A request that
        /// failed or was interrupted can report usage too.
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
        /// An overlay opens above the others and gets the focus.
        overlay_open: Overlay,
        /// An open overlay has new widgets. The UI keeps what the user did in
        /// a widget that is still there.
        overlay_update: Overlay,
        /// An overlay closes. A UI ignores an id that is not open.
        overlay_close: u32,
        /// A widget has new content, which takes the place of what it showed.
        /// A UI ignores a widget whose name it does not know.
        widget: Widget,
        /// What the core does now, or null when it is idle. Sent when it
        /// changes and after the response to `attach`.
        activity: ?Activity,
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
                .activity => |activity| if (activity) |shown| gpa.free(shown.text),
                .overlay_open, .overlay_update => |overlay| overlay.deinit(gpa),
                .overlay_close => {},
                .bindings => |bindings| {
                    for (bindings) |binding| {
                        gpa.free(binding.key);
                        gpa.free(binding.action);
                    }
                    gpa.free(bindings);
                },
                .actions => |available| {
                    for (available) |action| {
                        gpa.free(action.name);
                        gpa.free(action.label);
                    }
                    gpa.free(available);
                },
                .prompts_returned => |returned| gpa.free(returned.text),
                .usage => |report| {
                    gpa.free(report.model);
                    var session = report.session;
                    @import("models.zig").freeUsed(gpa, &session);
                },
                .replay_start, .replay_end, .prompt_start, .agent_start, .agent_end => {},
            }
        }
    };
};

/// What a UI sends to the core.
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
        from: Sink(core.Message),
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
            /// The level the user asks for. The model reasons at the nearest
            /// level that it supports, and the next model starts at it too.
            set_thinking: core.Level,
            /// The user pressed the key of the binding with this id, whose
            /// action the core runs.
            press: u32,
            /// The user submitted or cancelled in an overlay. A cancel closes it.
            overlay_event: @import("ui/overlay.zig").Event,
            /// Opens the dialog that picks the model.
            pick_model,
            /// A command that has its own rules in the sandbox is about to
            /// run: whether it may, and under which profile. The answer can
            /// wait for the user. Shims send it.
            sandbox_run: SandboxRun,
            /// The core's program takes the place of the core, as it is on
            /// disk now, and goes on with the session. Only the primary UI
            /// of the session may send it. The UI sends nothing until the
            /// response. After a result the connection ends, and the UI
            /// attaches again. Its attach answer comes from the new core, or
            /// from this one with a notice when the restart failed.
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
                .overlay_event => |event| event.deinit(gpa),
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
                .pick_model,
                => {},
            }
        }
    };
};

/// Where messages of type `T` go. `send` takes ownership of the message and
/// returns true, or returns false when the receiver is gone or refused it, and
/// then the sender frees the message.
pub fn Sink(comptime T: type) type {
    return struct {
        ctx: *anyopaque,
        sendFn: *const fn (ctx: *anyopaque, message: T) bool,

        pub fn send(self: @This(), message: T) bool {
            return self.sendFn(self.ctx, message);
        }

        pub fn eql(self: @This(), other: @This()) bool {
            return self.ctx == other.ctx and self.sendFn == other.sendFn;
        }
    };
}
