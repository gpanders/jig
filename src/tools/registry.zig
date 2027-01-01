//! Immutable tool and hook registry for a core, populated through `Builder`
//! during startup.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin_mod = @import("builtin");

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const trace = @import("../base/trace.zig");
const agents = @import("../prompt/agents.zig");
const system_prompt = @import("../prompt/prompt.zig");
const actions = @import("../protocol/actions.zig");
const attachments = @import("../protocol/attachments.zig");
const protocol = @import("../protocol/protocol.zig");
const results = @import("../protocol/result.zig");
const Presentation = results.Presentation;
const provider = @import("../providers/provider.zig");
const file_attachment = @import("file_attachment.zig");
const staged = @import("staged.zig");
const tools = @import("tools.zig");
const Tool = tools.Tool;

/// Dynamic tool provider (e.g. MCP servers). Returned tools must live as long
/// as the registry or until `reclaim` runs at a quiescent safe point.
pub const Dynamic = struct {
    pub const Match = enum { exact, namespace };

    pub const RefreshResult = struct {
        added: usize = 0,
        removed: usize = 0,
        total: usize = 0,
        changed: bool = false,
    };

    pub const SourceInfo = struct {
        name: []const u8,
        detail: []const u8 = "",
    };

    /// `pending` while a source still connects, otherwise `ready`.
    pub const Settled = enum { ready, pending };

    lookup: ?*const fn (*anyopaque, []const u8, Match) ?*const Tool = null,
    ctx: *anyopaque,
    list: *const fn (ctx: *anyopaque, arena: Allocator) Allocator.Error![]const *const Tool,
    /// Waits for pending dynamic tools until ready, `timeout` expires, or `abort` is set.
    /// Returns the state after the wait.
    settle: *const fn (ctx: *anyopaque, abort: *Latch, timeout: std.Io.Duration) Settled,
    /// Refreshes one named source, or all connected sources when `name` is null.
    refresh: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        name: ?[]const u8,
        abort: ?*Latch,
    ) anyerror!RefreshResult = null,
    /// Connects one named source, or all sources that are not connected when `name` is null.
    connect: ?*const fn (ctx: *anyopaque, name: ?[]const u8) anyerror!void = null,
    /// Triggers a non-blocking background refresh of all dynamic sources.
    refresh_async: ?*const fn (ctx: *anyopaque) void = null,
    /// Lists configured dynamic sources and their current status details.
    sources: ?*const fn (ctx: *anyopaque, arena: Allocator) Allocator.Error![]const SourceInfo = null,
    /// Frees retired tool snapshots when no caller holds pointers into them.
    reclaim: ?*const fn (ctx: *anyopaque) void = null,
};

pub const Call = struct {
    id: []const u8 = "",
    origin: enum { model, script, extension } = .extension,
    name: []const u8,
    args_json: []const u8,
    run: tools.Context.Metadata = .{},
    /// Stops the hooks about the call when the agent that made it stops.
    /// Null leaves them to the host's latch.
    abort: ?*const Latch = null,
};

/// System prompt sections, tool definitions, and ephemeral events sent on one
/// provider request.
pub const Prompt = struct {
    /// System prompt sections excluding tool guidelines.
    sections: []const system_prompt.Section,
    /// Tools offered in order. Hooks can remove or edit tool definitions but
    /// cannot add new ones.
    tools: tools.Set = .empty,
    /// Messages appended at the tail of this request only. Never stored in
    /// conversation history or sent to UIs.
    messages: []const provider.Posted = &.{},
    run: tools.Context.Metadata = .{},
    /// The step that the request belongs to. The first step after the agent
    /// was quiescent is 1.
    step: u32 = 0,
    /// USD that the agent and the agents below it spent since it was quiescent.
    cost: f64 = 0,
    /// Stops the hooks when the agent of the step stops. Null leaves them to
    /// the host's latch.
    abort: ?*const Latch = null,
};

/// An agent's move from one working directory to another.
pub const DirectoryChange = struct {
    old: []const u8,
    new: []const u8,
};

/// Why the `session_start` hooks run.
pub const SessionStart = enum { new, @"resume", reload };

/// Updated active UI views for a live surface.
pub const SurfaceViewChange = struct {
    id: []const u8,
    views: []const tools.Runtime.SurfaceViewer,
};

pub const Ui = struct {
    name: []const u8,
    options_json: []const u8,
    /// Accepted MIME types and patterns, in order of preference. A type that
    /// is listed exactly precedes one that a pattern matches.
    accept: []const []const u8 = &.{},
};

/// Converts content from one MIME type into another.
pub const Converter = struct {
    name: []const u8,
    ctx: ?*anyopaque = null,
    from: From,
    to: []const u8,
    convert: *const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        run: tools.Context.Metadata,
        input: Input,
        abort: ?*const Latch,
        diagnostics: *Diagnostics,
    ) anyerror!?Output,

    /// The sources that a converter accepts. Any one of them matches.
    pub const From = struct {
        /// MIME types or patterns.
        mime: []const []const u8 = &.{},
        /// Lowercase languages of fenced code blocks.
        lang: []const []const u8 = &.{},
    };

    pub const Source = union(enum) {
        mime: []const u8,
        /// Language of a fenced code block, matched without regard to case.
        lang: []const u8,
    };

    pub const Request = struct {
        source: Source,
        data: []const u8,
        path: ?[]const u8 = null,
        /// JSON options from the UI that requested the conversion.
        options: ?[]const u8 = null,
        /// Name of the UI that requested the conversion.
        ui: ?[]const u8 = null,
    };

    pub const Input = struct {
        /// The request, with a `lang` source in lowercase.
        request: Request,
        /// MIME type that the converter declares in `to`.
        to: []const u8,
    };

    pub const Output = struct {
        mime: []const u8,
        data: []const u8 = "",
        path: ?[]const u8 = null,
    };

    /// Returns `source`, with a `lang` in lowercase, when this converter accepts
    /// it and produces a MIME type accepted by `accept` (or any MIME type when
    /// `accept` is empty).
    pub fn match(self: *const Converter, source: Source, accept: []const []const u8) ?Source {
        if (accept.len > 0 and tools.content.acceptance(accept, self.to) == .none) return null;
        switch (source) {
            .mime => |mime| {
                if (std.mem.eql(u8, self.to, mime)) return null;
                for (self.from.mime) |pattern| {
                    if (tools.content.mimeMatches(pattern, mime)) return source;
                }
            },
            .lang => |lang| for (self.from.lang) |entry| {
                if (std.ascii.eqlIgnoreCase(entry, lang)) return .{ .lang = entry };
            },
        }
        return null;
    }
};

/// Normalized completion candidate returned by an attachment provider.
pub const CompleteItem = actions.CompleteItem;

/// Normalized completion response returned by an attachment provider.
pub const CompleteResult = actions.CompleteResult;

/// Captured content and optional UI presentation returned by an attachment resolver.
pub const ResolvedAttachment = struct {
    content: results.ResultContent,
    display: ?[]const u8 = null,
    mime: ?[]const u8 = null,
    details: ?protocol.Json = null,
    presentation: ?Presentation.Setting = null,
    file: ?tools.content.File = null,
    path_only: bool = false,
};

/// Registered prompt completion and reference resolution provider.
pub const AttachmentProvider = struct {
    name: []const u8,
    prefix: []const u8,
    description: []const u8 = "",
    icon: ?[]const u8 = null,
    complete_ctx: ?*anyopaque = null,
    resolve_ctx: ?*anyopaque = null,
    base: ?*const AttachmentProvider = null,
    complete: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        env: tools.Env,
        query: []const u8,
        abort: ?*const Latch,
        diagnostics: *Diagnostics,
    ) anyerror!CompleteResult = null,
    resolve: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        env: tools.Env,
        value: []const u8,
        abort: ?*const Latch,
        diagnostics: *Diagnostics,
    ) anyerror!ResolvedAttachment = null,
    normalize: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        env: tools.Env,
        value: []const u8,
    ) Allocator.Error![]const u8 = null,

    pub fn advertised(self: AttachmentProvider) attachments.AttachmentProvider {
        return .{
            .name = self.name,
            .prefix = self.prefix,
            .description = self.description,
            .icon = self.icon,
            .can_complete = self.complete != null,
            .can_resolve = self.resolve != null,
        };
    }
};

/// Tool hook failures block the call or withhold the current output.
/// Their notices omit diagnostics to avoid disclosing tool data.
pub const Hook = struct {
    name: []const u8,
    ctx: ?*anyopaque = null,
    /// Mutates `prompt` for a single step without altering conversation
    /// state. Any added slices must live at least as long as `arena`.
    step_start: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        prompt: *Prompt,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// Runs after a step ends (reply and any tool calls finished), including
    /// after an interrupt. Bounded by the hook time limit.
    step_end: ?*const fn (
        ctx: ?*anyopaque,
        run: tools.Context.Metadata,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// Returns a block reason (sent as a failed result) or null to allow the call.
    tool_call: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        call: Call,
    ) anyerror!?[]const u8 = null,
    /// Edits one staged update before delivery.
    tool_yield: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        call: Call,
        update: *staged.Update,
    ) anyerror!void = null,
    /// Edits the final result before delivery to the model or script.
    tool_result: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        call: Call,
        result: *tools.Result,
    ) anyerror!void = null,
    /// Runs when a session starts or resumes, and after a reload. The next
    /// turn waits for it. `run` describes the root agent.
    session_start: ?*const fn (
        ctx: ?*anyopaque,
        run: tools.Context.Metadata,
        reason: SessionStart,
        abort: ?*const Latch,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// Runs once for each new agent, before its first turn's `turn_start` hooks.
    /// `abort` stops the hook when the agent stops.
    agent_spawn: ?*const fn (
        ctx: ?*anyopaque,
        run: tools.Context.Metadata,
        abort: ?*const Latch,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// Runs each time an agent becomes quiescent. The agent can start to run
    /// again before the hook returns. Per-agent interrupts do not stop the hook;
    /// `abort` stops it when the core shuts down after the grace period.
    agent_quiescent: ?*const fn (
        ctx: ?*anyopaque,
        run: tools.Context.Metadata,
        end: agents.WorkEnd,
        abort: ?*const Latch,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// Runs on the thread that stops an agent, so it must not block.
    agent_stop: ?*const fn (ctx: ?*anyopaque, agent_id: []const u8) void = null,
    /// `abort` stops the hook when the agent of the turn stops. Null leaves
    /// it to the host's latch.
    turn_start: ?*const fn (
        ctx: ?*anyopaque,
        run: tools.Context.Metadata,
        abort: ?*const Latch,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// Returns a prompt that continues the turn, or null to let it end. The
    /// prompt must live at least as long as `arena`.
    before_turn_end: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        run: tools.Context.Metadata,
        abort: ?*const Latch,
        diagnostics: *Diagnostics,
    ) anyerror!?[]const u8 = null,
    /// Runs when a turn ends, including after an interrupt. Bounded by the hook
    /// time limit.
    turn_end: ?*const fn (
        ctx: ?*anyopaque,
        run: tools.Context.Metadata,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// Runs after an agent changed its working directory. `run.cwd` is the
    /// new directory.
    change_directory: ?*const fn (
        ctx: ?*anyopaque,
        run: tools.Context.Metadata,
        change: DirectoryChange,
        abort: ?*const Latch,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// Runs after a live surface's active UI views change.
    surface_view: ?*const fn (
        ctx: ?*anyopaque,
        run: tools.Context.Metadata,
        change: SurfaceViewChange,
        abort: ?*const Latch,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// Mutates attaching UI options. Added slices must live at least as long
    /// as `arena`.
    ui_attach: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        ui: *Ui,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
};

/// Per-call error buffer populated by failing hooks for user notices.
pub const Diagnostics = struct {
    buffer: [256]u8 = undefined,
    len: u16 = 0,

    /// Copies up to `buffer.len` bytes of `text`.
    pub fn set(self: *Diagnostics, text: []const u8) void {
        const len: u16 = @intCast(@min(text.len, self.buffer.len));
        @memcpy(self.buffer[0..len], text[0..len]);
        self.len = len;
    }

    pub fn message(self: *const Diagnostics) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub const Registry = struct {
    tools: Tools,
    hooks: []const Hook = &.{},
    converters: []const Converter = &.{},
    attachment_providers: []const *const AttachmentProvider = &.{},
    /// Listed after `tools`. Static entries in `tools` take precedence on name collision.
    dynamic: ?Dynamic = null,

    /// Static tools by name, in the order they were first registered.
    pub const Tools = std.array_hash_map.String(*const Tool);

    /// No tools and no hooks.
    pub const empty: Registry = .{ .tools = .empty };

    /// The built-in tools and no hooks. `deinit` frees it.
    pub fn builtin(gpa: Allocator) Allocator.Error!Registry {
        var list: Tools = .empty;
        try list.ensureTotalCapacity(gpa, tools.builtin.len);
        for (tools.builtin) |tool| list.putAssumeCapacityNoClobber(tool.name, tool);
        return .{ .tools = list, .attachment_providers = &.{&file_attachment.provider} };
    }

    pub fn deinit(self: *Registry, gpa: Allocator) void {
        self.tools.deinit(gpa);
        self.* = undefined;
    }

    pub fn find(self: *const Registry, name: []const u8) ?*const Tool {
        if (self.tools.get(name)) |tool| return tool;
        return self.findDynamic(name, .exact);
    }

    pub fn hasNamespace(self: *const Registry, name: []const u8) bool {
        if (self.tools.contains(name)) return false;
        for (self.tools.keys()) |key| if (memberOf(key, name)) return true;
        return self.findDynamic(name, .namespace) != null;
    }

    pub fn memberOf(key: []const u8, name: []const u8) bool {
        return std.mem.startsWith(u8, key, name) and std.mem.startsWith(u8, key[name.len..], "__");
    }

    fn findDynamic(self: *const Registry, name: []const u8, match: Dynamic.Match) ?*const Tool {
        const more = self.dynamic orelse return null;
        if (more.lookup) |lookup| return lookup(more.ctx, name, match);
        var buffer: [16 * 1024]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const listed = more.list(more.ctx, fixed.allocator()) catch return null;
        for (listed) |tool| switch (match) {
            .exact => if (std.mem.eql(u8, tool.name, name)) return tool,
            .namespace => if (memberOf(tool.name, name)) return tool,
        };
        return null;
    }

    /// The definitions of the current tool set, generated from the static tool
    /// set and the current dynamic tool set.
    pub fn definitions(self: *const Registry, arena: Allocator) Allocator.Error!tools.Set {
        var set = try tools.definitionsOf(arena, self.tools.values());
        const more = self.dynamic orelse return set;
        const listed = try more.list(more.ctx, arena);
        try set.ensureUnusedCapacity(arena, listed.len);
        for (listed) |tool| {
            if (set.contains(tool.name)) continue;
            set.putAssumeCapacity(tool.name, try tool.definition(arena));
        }
        return set;
    }

    pub const Settled = Dynamic.Settled;

    /// Waits as `Dynamic.settle` does. Returns `ready` at once without dynamic
    /// tools.
    pub fn settle(self: *const Registry, abort: *Latch, timeout: std.Io.Duration) Settled {
        const more = self.dynamic orelse return .ready;
        return more.settle(more.ctx, abort, timeout);
    }

    /// Executes tool `name` after its `tool_call` hooks, for a caller other
    /// than the model. Allocates into `arena` and returns slices backed by it.
    pub fn call(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        name: []const u8,
        args_json: []const u8,
    ) tools.Result {
        return self.run(ctx, arena, name, self.find(name), args_json, .launch);
    }

    /// Executes a nested tool inline.
    pub fn callTool(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        tool: *const Tool,
        args_json: []const u8,
    ) tools.Result {
        return self.run(ctx, arena, tool.name, tool, args_json, .nested);
    }

    pub fn callStep(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        tool: *const Tool,
        args: []const u8,
        saved: ?[]const u8,
    ) tools.Result {
        return self.run(ctx, arena, tool.name, tool, args, .{ .step = saved });
    }

    const Mode = union(enum) { launch, nested, step: ?[]const u8 };

    fn run(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        name: []const u8,
        found: ?*const Tool,
        args_json: []const u8,
        mode: Mode,
    ) tools.Result {
        const made: Call = .{
            .name = name,
            .id = ctx.call.call_id,
            .origin = if (ctx.call.script) .script else .extension,
            .args_json = args_json,
            .run = ctx.env.metadata,
            .abort = ctx.call.abort,
        };
        const notify: ?tools.Notify = if (ctx.runtime) |*rt| rt.asNotify() else null;
        if (mode == .launch or made.origin == .script) {
            if (self.checkCall(notify, arena, made)) |blocked| return blocked;
        }
        if (ctx.call.abort.isSet()) return tools.plainResult(arena, "not run: aborted by user", true);
        if (made.origin == .script and ctx.call.callback != null) {
            return self.executeWithResultHook(notify, arena, ctx, name, found, args_json, made);
        }
        const result = self.executeScoped(ctx, arena, made, found, mode);
        if (made.origin == .script) return self.changeResult(notify, arena, made, result);
        return result;
    }

    fn executeWithResultHook(
        self: *const Registry,
        notify: ?tools.Notify,
        arena: Allocator,
        ctx: tools.Context,
        name: []const u8,
        found: ?*const Tool,
        args_json: []const u8,
        made: Call,
    ) tools.Result {
        const tool = found orelse return tools.fail(arena, "unknown tool: {s}", .{name});
        const split = splitBackground(arena, tool, args_json) catch |err| return switch (err) {
            error.InvalidBackground => tools.fail(arena, "invalid arguments for {s}: background must be a boolean", .{
                tool.name,
            }),
            error.ForegroundOnly => tools.fail(arena, "{s} cannot run in the background", .{tool.name}),
            error.OutOfMemory => tools.fail(arena, "out of memory", .{}),
        };
        if (split.background and split.chosen) {
            return tools.fail(arena, "{s}: a call with a callback cannot run in the background", .{tool.name});
        }
        return Forward.runHooked(self, notify, made, ctx, arena, tool, split.args_json);
    }

    /// Runs the `tool_call` hooks. Returns the result of a blocked call, or
    /// null when every hook allows it.
    pub fn checkCall(self: *const Registry, notify: ?tools.Notify, arena: Allocator, made: Call) ?tools.Result {
        if (made.abort) |abort| {
            if (abort.isSet()) return tools.plainResult(arena, "not run: aborted by user", true);
        }
        for (self.hooks) |hook| {
            const allow = hook.tool_call orelse continue;
            if (made.abort) |abort| {
                if (abort.isSet()) return tools.plainResult(arena, "not run: aborted by user", true);
            }
            const span = beginHook("tool_call", hook);
            defer span.end();
            const reason = allow(hook.ctx, arena, made) catch |err| {
                if (err == error.Interrupted) {
                    return tools.plainResult(arena, "not run: aborted by user", true);
                }
                failed(notify, hook, "tool_call", err, null);
                return tools.fail(arena, "not run: the hook {s} failed in tool_call", .{hook.name});
            };
            if (reason) |text| return tools.plainResult(arena, text, true);
        }
        return null;
    }

    /// Executes `found` with yield hooks. The caller runs call and result hooks.
    pub fn execute(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        made: Call,
        found: ?*const Tool,
    ) tools.Result {
        return self.executeScoped(ctx, arena, made, found, .launch);
    }

    fn executeScoped(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        made: Call,
        found: ?*const Tool,
        mode: Mode,
    ) tools.Result {
        const tool = found orelse return tools.fail(arena, "unknown tool: {s}", .{made.name});
        const split = splitBackground(arena, tool, made.args_json) catch |err| {
            const refusal = switch (err) {
                error.InvalidBackground => tools.fail(
                    arena,
                    "invalid arguments for {s}: background must be a boolean",
                    .{tool.name},
                ),
                error.ForegroundOnly => tools.fail(arena, "{s} cannot run in the background", .{tool.name}),
                error.OutOfMemory => tools.fail(arena, "out of memory", .{}),
            };
            return if (tool.stage != null) stagedFailure(refusal) else refusal;
        };
        const run_args = split.args_json;
        if (tool.stage) |stage| {
            const schedule = mode == .launch and made.origin != .extension and ctx.call.receivers.len == 0;
            if (schedule and split.background) return self.stagedLaunch(ctx, arena, tool, made.id, run_args, null);
            const promote = schedule and !split.chosen and tool.background and
                if (ctx.runtime) |rt| rt.hasJobs() else false;
            const until: staged.Until = if (mode == .step) .stage else if (promote) .offer else .completed;
            const state = if (mode == .step) mode.step else null;
            const out = run: {
                if (schedule and tool.background) if (ctx.runtime) |rt| if (rt.acquireJobs()) |lease| {
                    defer lease.release();
                    break :run lease.jobs.runForeground(ctx, arena, tool, run_args, .{ .staged = .{
                        .registry = self.*,
                        .made = made,
                        .until = until,
                    } });
                };
                break :run self.runStaged(ctx, arena, tool, stage, run_args, made, .{
                    .until = until,
                    .state = state,
                    .launch = mode == .launch,
                }) catch tools.fail(arena, "out of memory", .{});
            };
            if (out.ended == null) return stagedFailure(out);
            if (promote and out.next != null) return self.stagedLaunch(ctx, arena, tool, made.id, run_args, out);
            return out;
        }
        if (ctx.call.callback != null) {
            if (split.background and split.chosen) {
                return tools.fail(arena, "{s}: a call with a callback cannot run in the background", .{tool.name});
            }
            return Forward.run(ctx, arena, tool, run_args);
        }
        if (mode == .step) return tool.evaluate(ctx, arena, run_args, mode.step);
        if (mode == .nested) return tool.run(ctx, arena, run_args);
        if (split.background) return launch(ctx, arena, tool, run_args, null, null);
        const automatic = !split.chosen and tool.background and tool.hasAdvance();
        const result = run: {
            const can_detach = ctx.turn != null and ctx.turn.?.detach != null;
            if (can_detach and tool.background) {
                if (ctx.runtime) |rt| {
                    if (rt.acquireJobs()) |lease| {
                        defer lease.release();
                        const until: tools.Jobs.Foreground = if (automatic) .offer else .completed;
                        break :run lease.jobs.runForeground(ctx, arena, tool, run_args, until);
                    }
                }
            }
            if (automatic) break :run tool.runUntilOffer(ctx, arena, run_args);
            break :run tool.run(ctx, arena, run_args);
        };
        if (result.next == null) return result;
        return launch(ctx, arena, tool, run_args, result, null);
    }

    fn stagedFailure(failure: tools.Result) tools.Result {
        var result = failure;
        result.ended = staged.Ended.of(failure);
        return result;
    }

    const YieldHooks = struct {
        hooks: []const Hook,
        call: Call,
        notify: ?tools.Notify,
        withheld: bool = false,

        fn receive(ptr: *anyopaque, arena: Allocator, update: *staged.Update) Allocator.Error!staged.Receiver.Answer {
            const self: *YieldHooks = @ptrCast(@alignCast(ptr));
            for (self.hooks) |hook| {
                const edit = hook.tool_yield orelse continue;
                const span = beginHook("tool_yield", hook);
                defer span.end();
                edit(hook.ctx, arena, self.call, update) catch |err| {
                    self.withheld = true;
                    update.* = .{};
                    if (err == error.Interrupted) return .{ .end = staged.failure("interrupted") };
                    failed(self.notify, hook, "tool_yield", err, null);
                    const reason = "the update is withheld: the hook {s} failed in tool_yield";
                    const text = try arena.print(reason, .{hook.name});
                    return .{ .end = staged.failure(text) };
                };
            }
            return .more;
        }
    };

    fn stagedLaunch(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        tool: *const Tool,
        parent_id: []const u8,
        args: []const u8,
        initial: ?tools.Result,
    ) tools.Result {
        const result = launch(ctx, arena, tool, args, initial, .{ .id = parent_id, .hooks = self.hooks });
        if (!result.is_error) return result;
        var ended: staged.Ended = .of(result);
        if (initial) |first| {
            const paused = staged.Ended.of(first).paused;
            ended.completed.yielded = paused.yielded;
            ended.completed.separator = paused.separator;
            ended.completed.separate(arena) catch return stagedFailure(result);
        }
        return ended.toolResult(arena) catch stagedFailure(result);
    }

    pub fn runJob(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        tool: *const Tool,
        args: []const u8,
        state: ?[]const u8,
        job: tools.Jobs.Handle,
    ) tools.Result {
        const stage = tool.stage orelse return tools.fail(arena, "cannot resume tool", .{});
        const made = jobCall(ctx, tool, args);
        const result = self.runStaged(ctx, arena, tool, stage, args, made, .{
            .until = .completed,
            .state = state,
            .job = job,
        }) catch
            stagedFailure(tools.fail(arena, "out of memory", .{}));
        return self.finishJob(ctx, arena, tool, args, result, job);
    }

    /// Runs the `tool_result` hooks on the final result of a staged job.
    pub fn finishJob(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        tool: *const Tool,
        args: []const u8,
        result: tools.Result,
        job: tools.Jobs.Handle,
    ) tools.Result {
        job.finishStaged();
        const notify = if (ctx.runtime) |*rt| rt.asNotify() else null;
        return self.changeResult(notify, arena, jobCall(ctx, tool, args), result);
    }

    fn jobCall(ctx: tools.Context, tool: *const Tool, args: []const u8) Call {
        return .{
            .name = tool.name,
            .args_json = args,
            .id = ctx.call.call_id,
            .origin = if (ctx.call.script) .script else .model,
            .run = ctx.env.metadata,
            .abort = ctx.call.abort,
        };
    }

    /// Runs the stages of a model or script call in the foreground.
    pub fn runStages(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        tool: *const Tool,
        args: []const u8,
        made: Call,
        until: staged.Until,
    ) tools.Result {
        const stage = tool.stage orelse return stagedFailure(tools.fail(arena, "{s} has no stages", .{tool.name}));
        return self.runStaged(ctx, arena, tool, stage, args, made, .{
            .until = until,
            .state = null,
            .launch = true,
        }) catch stagedFailure(tools.fail(arena, "out of memory", .{}));
    }

    fn runStaged(
        self: *const Registry,
        ctx: tools.Context,
        arena: Allocator,
        tool: *const Tool,
        stage: staged.Execute,
        run_args: []const u8,
        made: Call,
        options: struct {
            until: staged.Until,
            state: ?[]const u8,
            job: ?tools.Jobs.Handle = null,
            launch: bool = false,
        },
    ) Allocator.Error!tools.Result {
        const for_model = options.launch and !ctx.call.script;
        const hooked = made.origin != .extension;
        var live: staged.Live = .{ .gpa = ctx.env.gpa orelse arena, .call = ctx.call, .tool = tool.name };
        defer live.deinit();
        var output: YieldHooks = .{
            .hooks = self.hooks,
            .call = made,
            .notify = if (ctx.runtime) |*rt| rt.asNotify() else null,
        };
        const before: []const staged.Receiver = if (hooked and self.has("tool_yield"))
            &.{.{ .ctx = &output, .receive = YieldHooks.receive }}
        else
            &.{};
        const receivers = try std.mem.concat(arena, staged.Receiver, &.{
            before, ctx.call.receivers, &.{live.receiver()},
        });
        var staged_run: staged.Run = .init(
            ctx.env.gpa orelse arena,
            arena,
            ctx.env.io,
            ctx.call.abort,
            receivers,
            if (for_model) .kept else .discarded,
        );
        defer staged_run.deinit();
        staged_run.job = options.job;
        staged_run.live = &live;
        var ended = try staged_run.drive(tool, stage, ctx, run_args, options.state, options.until);
        if (output.withheld) ended.completed.withheld = true;
        return ended.toolResult(arena);
    }

    /// Forwards one call's output to the caller's callback.
    pub const Forward = struct {
        io: std.Io,
        gpa: Allocator,
        callback: tools.Callback,
        abort: *Latch,
        state: Locked(State) = .init(.{}),

        const State = struct {
            passed: bool = false,
            /// The JSON value that the function returned to end the call,
            /// owned by `gpa`.
            done: ?[]const u8 = null,
        };

        /// Runs `tool` and passes each value of its output to `Call.callback`.
        /// The call ends with the first value that the function returns.
        pub fn run(ctx: tools.Context, arena: Allocator, tool: *const Tool, args_json: []const u8) tools.Result {
            return runHooked(null, null, null, ctx, arena, tool, args_json);
        }

        fn runHooked(
            registry: ?*const Registry,
            notify: ?tools.Notify,
            made: ?Call,
            ctx: tools.Context,
            arena: Allocator,
            tool: *const Tool,
            args_json: []const u8,
        ) tools.Result {
            const callback = ctx.call.callback orelse return tool.run(ctx, arena, args_json);
            var self: Forward = .{
                .io = ctx.env.io,
                .gpa = ctx.env.gpa orelse arena,
                .callback = callback,
                .abort = ctx.call.abort,
            };
            defer if (self.state.inner.done) |json| self.gpa.free(json);
            var inner = ctx;
            inner.call.callback = .{ .ctx = &self, .call = pass };
            inner.call.output = .{ .ctx = &self, .send = send };
            var result = tool.run(inner, arena, args_json);
            if (registry) |reg| {
                if (made) |call_info| result = reg.changeResult(notify, arena, call_info, result);
            }
            const before = self.read();
            if (before.done == null) {
                const rest = unpassed(result, before.passed);
                if (rest.len > 0) inner.call.show(rest);
            }
            const json = self.read().done orelse return result;
            return ended(arena, arena.dupe(u8, json) catch return tools.fail(arena, "out of memory", .{}));
        }

        fn read(self: *Forward) State {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            return guard.value.*;
        }

        /// Returns `result`'s unshown output that the callback has not yet received.
        fn unpassed(result: tools.Result, passed: bool) []const u8 {
            if (!result.is_error) return result.rest orelse if (passed) "" else result.text;
            const problem = result.problem orelse return "";
            const before = std.mem.cutSuffix(u8, result.rest orelse return "", problem) orelse return "";
            return if (before.len > 0 and before[before.len - 1] == '\n') before[0 .. before.len - 1] else before;
        }

        fn ended(arena: Allocator, json: []const u8) tools.Result {
            const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch
                return tools.fail(arena, "out of memory", .{});
            if (value == .string) return tools.plainResult(arena, value.string, false);
            var result = tools.plainResult(arena, json, false);
            result.details_json = json;
            return result;
        }

        fn send(ctx: *anyopaque, _: []const u8, text: []const u8) void {
            const self: *Forward = @ptrCast(@alignCast(ctx));
            const json = std.json.Stringify.valueAlloc(self.gpa, text, .{}) catch return;
            defer self.gpa.free(json);
            _ = pass(ctx, json);
        }

        fn pass(ctx: *anyopaque, json: []const u8) tools.Callback.Answer {
            const self: *Forward = @ptrCast(@alignCast(ctx));
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            if (guard.value.done) |done| return .{ .done = done };
            guard.value.passed = true;
            const answer = self.callback.call(self.callback.ctx, json);
            if (answer != .done) return answer;
            guard.value.done = self.gpa.dupe(u8, answer.done) catch return .aborted;
            self.abort.set(self.io);
            return answer;
        }
    };

    const Split = struct {
        background: bool,
        /// Whether the arguments set `background`.
        chosen: bool = false,
        args_json: []const u8,
    };

    /// Whether a call of `tool` with `args_json` runs as a job, and its
    /// arguments without jig's `background` flag.
    fn splitBackground(
        arena: Allocator,
        tool: *const Tool,
        args_json: []const u8,
    ) (Allocator.Error || error{ InvalidBackground, ForegroundOnly })!Split {
        if (!tools.schema.mayHaveBackground(args_json)) {
            return .{ .background = false, .args_json = args_json };
        }
        const bg_schema = try tools.schema.backgroundSchema(arena, tool.parameters_json);
        var background = false;
        const flag = if (tool.background)
            tool.background_parameters_json != null or bg_schema.can_add or bg_schema.is_boolean
        else
            bg_schema.can_add;
        if (!flag) return .{ .background = background, .args_json = args_json };
        const stripped = try tools.schema.stripBackground(arena, args_json);
        if (stripped.background) |chosen| background = chosen;
        if (background and !tool.background) return error.ForegroundOnly;
        return .{
            .background = background,
            .chosen = stripped.background != null,
            .args_json = stripped.args_json,
        };
    }

    fn launch(
        ctx: tools.Context,
        arena: Allocator,
        tool: *const Tool,
        args_json: []const u8,
        initial: ?tools.Result,
        parent: ?tools.Jobs.Response.Parent,
    ) tools.Result {
        const lease = (if (ctx.runtime) |rt| rt.acquireJobs() else null) orelse
            return tools.fail(arena, "background jobs are not available here", .{});
        defer lease.release();
        var response: tools.Jobs.Response = .{
            .arena = arena,
            .initial = initial,
            .name = tool.name,
            .parent = parent,
        };
        lease.jobs.launch(ctx, tool, args_json, &response) catch |err| return backgroundStartError(arena, err);
        return response.result;
    }

    fn backgroundStartError(arena: Allocator, err: tools.Jobs.Error) tools.Result {
        return switch (err) {
            error.TooManyJobs => tools.fail(
                arena,
                "cannot start background job: maximum running jobs reached",
                .{},
            ),
            else => tools.fail(arena, "cannot start background job: {s}", .{@errorName(err)}),
        };
    }

    /// Returns `result` after running `tool_result` hooks. Applies to `.model`
    /// and `.script` calls, never `.extension` calls.
    pub fn changeResult(
        self: *const Registry,
        notify: ?tools.Notify,
        arena: Allocator,
        made: Call,
        result: tools.Result,
    ) tools.Result {
        std.debug.assert(made.origin != .extension);
        if (result.ended) |ended| if (ended == .completed and ended.completed.withheld) return result;
        var current = result;
        for (self.hooks) |hook| {
            const edit = hook.tool_result orelse continue;
            const span = beginHook("tool_result", hook);
            defer span.end();
            var changed = current;
            if (edit(hook.ctx, arena, made, &changed)) {
                current = changed;
            } else |err| {
                failed(notify, hook, "tool_result", err, null);
                const message = "the result is withheld: the hook {s} failed in tool_result";
                const withheld = tools.fail(arena, message, .{hook.name});
                if (result.ended) |ended| if (ended == .completed) {
                    var rejected = ended;
                    const job = switch (ended.completed.outcome) {
                        .success, .failure => |original| original.job,
                    };
                    rejected.completed.outcome = staged.failure(withheld.text);
                    rejected.completed.outcome.failure.job = job;
                    rejected.completed.withheld = true;
                    rejected.completed.separate(arena) catch return withheld;
                    return rejected.toolResult(arena) catch withheld;
                };
                return withheld;
            }
        }
        return current;
    }

    /// Renders a tool call for the UI. Returns null if the tool hides the call,
    /// renders string arguments with schema `contentMediaType` as code parts,
    /// or falls back to raw `args_json`.
    pub fn renderCall(
        self: *const Registry,
        arena: Allocator,
        ctx: tools.RenderContext,
        name: []const u8,
        args_json: []const u8,
    ) Allocator.Error!?tools.RenderedCall {
        if (self.find(name)) |tool| {
            if (tool.stage != null) return rendersAs(arena, try formatCall(arena, ctx, tool, args_json));
            var rendered = if (tool.render_call) |show|
                try show(tool, ctx, arena, args_json) orelse return null
            else if (ctx.partial)
                tools.RenderedCall{ .summary = &.{} }
            else if (try renderMediaTypeArgs(arena, tool.parameters_json, args_json)) |r|
                r
            else
                tools.RenderedCall{ .summary = try tools.content.text(arena, args_json) };
            if (rendered.icon == null) rendered.icon = tool.icon;
            return rendered;
        }
        if (ctx.partial) return .{ .summary = &.{} };
        return .{ .summary = try tools.content.text(arena, args_json) };
    }

    fn rendersAs(arena: Allocator, setting: Presentation.Setting) Allocator.Error!?tools.RenderedCall {
        const shown = switch (setting) {
            .hidden => return null,
            .shown => |shown| shown,
        };
        return .{
            .icon = shown.icon,
            .summary = if (shown.summary) |summary| try summary.spans(arena) else &.{},
            .body = shown.body orelse &.{},
        };
    }

    /// How a UI displays a call of `tool`, with defaults in place of the
    /// fields that the tool omits.
    pub fn formatCall(
        arena: Allocator,
        ctx: tools.RenderContext,
        tool: *const Tool,
        args_json: []const u8,
    ) Allocator.Error!Presentation.Setting {
        const given = if (tool.format) |format| try format(tool, ctx, arena, args_json) else null;
        return withCallDefaults(arena, ctx, tool, args_json, given);
    }

    /// `given` with defaults in place of omitted fields. Null selects every
    /// default.
    pub fn withCallDefaults(
        arena: Allocator,
        ctx: tools.RenderContext,
        tool: *const Tool,
        args_json: []const u8,
        given: ?Presentation.Setting,
    ) Allocator.Error!Presentation.Setting {
        var shown: Presentation = if (given) |setting| switch (setting) {
            .hidden => return .hidden,
            .shown => |presentation| presentation,
        } else .{};
        if (shown.icon == null) shown.icon = tool.icon;
        if (shown.summary != null and shown.body != null) return .{ .shown = shown };
        const default: tools.RenderedCall = if (ctx.partial)
            .{ .summary = &.{} }
        else
            try renderMediaTypeArgs(arena, tool.parameters_json, args_json) orelse
                .{ .summary = try tools.content.text(arena, args_json) };
        if (shown.summary == null) shown.summary = try .init(arena, default.summary);
        if (shown.body == null and default.body.len > 0) shown.body = default.body;
        return .{ .shown = shown };
    }

    pub fn hasRenderProgress(self: *const Registry, name: []const u8) bool {
        const tool = self.find(name) orelse return false;
        return tool.render_progress != null;
    }

    /// Formats live progress for `name`, or returns null when the tool uses default UI rendering.
    pub fn renderProgress(
        self: *const Registry,
        arena: Allocator,
        ctx: tools.RenderContext,
        name: []const u8,
        info: tools.ProgressInfo,
    ) Allocator.Error!?tools.content.Content {
        const tool = self.find(name) orelse return null;
        const show = tool.render_progress orelse return null;
        return show(tool, ctx, arena, info);
    }

    fn has(self: *const Registry, comptime field: []const u8) bool {
        for (self.hooks) |hook| if (@field(hook, field) != null) return true;
        return false;
    }

    fn dispatchMutate(
        self: *const Registry,
        comptime field: []const u8,
        arena: Allocator,
        initial: anytype,
        notify: ?tools.Notify,
    ) @TypeOf(initial) {
        var current = initial;
        for (self.hooks) |hook| {
            const change = @field(hook, field) orelse continue;
            const span = beginHook(field, hook);
            defer span.end();
            var changed = current;
            var diagnostics: Diagnostics = .{};
            if (change(hook.ctx, arena, &changed, &diagnostics)) {
                current = changed;
            } else |err| {
                failed(notify, hook, field, err, &diagnostics);
            }
        }
        return current;
    }

    fn dispatchVoid(
        self: *const Registry,
        comptime field: []const u8,
        args: anytype,
        notify: ?tools.Notify,
    ) void {
        for (self.hooks) |hook| {
            const callback = @field(hook, field) orelse continue;
            const span = beginHook(field, hook);
            defer span.end();
            var diagnostics: Diagnostics = .{};
            @call(.auto, callback, .{hook.ctx} ++ args ++ .{&diagnostics}) catch |err| {
                failed(notify, hook, field, err, &diagnostics);
            };
        }
    }

    /// Applies all `step_start` hooks to `prompt` and returns the result.
    pub fn stepStart(
        self: *const Registry,
        arena: Allocator,
        prompt: Prompt,
        notify: ?tools.Notify,
    ) Prompt {
        return self.dispatchMutate("step_start", arena, prompt, notify);
    }

    pub fn hasStepEnd(self: *const Registry) bool {
        return self.has("step_end");
    }

    pub fn stepEnd(
        self: *const Registry,
        about: tools.Context.Metadata,
        notify: ?tools.Notify,
    ) void {
        self.dispatchVoid("step_end", .{about}, notify);
    }

    /// Applies all `ui_attach` hooks to `ui` and returns the result.
    pub fn uiAttach(self: *const Registry, arena: Allocator, ui: Ui, notify: ?tools.Notify) Ui {
        return self.dispatchMutate("ui_attach", arena, ui, notify);
    }

    pub fn hasSessionStart(self: *const Registry) bool {
        return self.has("session_start");
    }

    pub fn sessionStart(
        self: *const Registry,
        about: tools.Context.Metadata,
        reason: SessionStart,
        abort: ?*const Latch,
        notify: ?tools.Notify,
    ) void {
        self.dispatchVoid("session_start", .{ about, reason, abort }, notify);
    }

    pub fn hasAgentSpawn(self: *const Registry) bool {
        return self.has("agent_spawn");
    }

    pub fn agentSpawn(
        self: *const Registry,
        about: tools.Context.Metadata,
        abort: ?*const Latch,
        notify: ?tools.Notify,
    ) void {
        self.dispatchVoid("agent_spawn", .{ about, abort }, notify);
    }

    pub fn hasAgentQuiescent(self: *const Registry) bool {
        return self.has("agent_quiescent");
    }

    pub fn agentQuiescent(
        self: *const Registry,
        about: tools.Context.Metadata,
        end: agents.WorkEnd,
        abort: ?*const Latch,
        notify: ?tools.Notify,
    ) void {
        self.dispatchVoid("agent_quiescent", .{ about, end, abort }, notify);
    }

    pub fn hasTurnStart(self: *const Registry) bool {
        return self.has("turn_start");
    }

    pub fn turnStart(
        self: *const Registry,
        about: tools.Context.Metadata,
        abort: ?*const Latch,
        notify: ?tools.Notify,
    ) void {
        self.dispatchVoid("turn_start", .{ about, abort }, notify);
    }

    pub fn hasBeforeTurnEnd(self: *const Registry) bool {
        return self.has("before_turn_end");
    }

    /// Runs every `before_turn_end` hook and appends the prompts they return
    /// to `prompts`, which lives in `arena`.
    pub fn beforeTurnEnd(
        self: *const Registry,
        arena: Allocator,
        about: tools.Context.Metadata,
        abort: ?*const Latch,
        notify: ?tools.Notify,
        prompts: *std.ArrayList([]const u8),
    ) Allocator.Error!void {
        for (self.hooks) |hook| {
            const before_end = hook.before_turn_end orelse continue;
            const span = beginHook("before_turn_end", hook);
            defer span.end();
            var diagnostics: Diagnostics = .{};
            const prompt = before_end(hook.ctx, arena, about, abort, &diagnostics) catch |err| {
                failed(notify, hook, "before_turn_end", err, &diagnostics);
                continue;
            } orelse continue;
            try prompts.append(arena, prompt);
        }
    }

    pub fn hasTurnEnd(self: *const Registry) bool {
        return self.has("turn_end");
    }

    pub fn hasConverter(self: *const Registry, source: Converter.Source, accept: []const []const u8) bool {
        for (self.converters) |*entry| {
            if (entry.match(source, accept) != null) return true;
        }
        return false;
    }

    /// Returns the registered attachment provider with `name`, or null.
    pub fn attachmentProvider(self: *const Registry, name: []const u8) ?*const AttachmentProvider {
        for (self.attachment_providers) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    /// Returns whether at least one registered attachment provider implements `complete`.
    pub fn hasCompletableAttachment(self: *const Registry) bool {
        for (self.attachment_providers) |entry| {
            if (entry.complete != null) return true;
        }
        return false;
    }

    /// Allocates advertised protocol metadata for all registered attachment providers.
    pub fn advertisedAttachments(
        self: *const Registry,
        gpa: Allocator,
    ) Allocator.Error![]const attachments.AttachmentProvider {
        if (self.attachment_providers.len == 0) return &.{};
        const out = try gpa.alloc(attachments.AttachmentProvider, self.attachment_providers.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |entry| {
                gpa.free(entry.name);
                gpa.free(entry.prefix);
                if (entry.description.len > 0) gpa.free(entry.description);
                if (entry.icon) |icon| gpa.free(icon);
            }
            gpa.free(out);
        }
        for (self.attachment_providers) |entry| {
            const name = try gpa.dupe(u8, entry.name);
            errdefer gpa.free(name);
            const prefix = try gpa.dupe(u8, entry.prefix);
            errdefer gpa.free(prefix);
            const description: []const u8 = if (entry.description.len > 0)
                try gpa.dupe(u8, entry.description)
            else
                "";
            errdefer if (description.len > 0) gpa.free(description);
            const icon: ?[]const u8 = if (entry.icon) |raw| try gpa.dupe(u8, raw) else null;
            out[built] = .{
                .name = name,
                .prefix = prefix,
                .description = description,
                .icon = icon,
                .can_complete = entry.complete != null,
                .can_resolve = entry.resolve != null,
            };
            built += 1;
        }
        return out;
    }

    /// Runs `entry` when it matches. A failure emits a notice and returns null.
    pub fn runConverter(
        entry: *const Converter,
        arena: Allocator,
        about: tools.Context.Metadata,
        request: Converter.Request,
        accept: []const []const u8,
        abort: ?*const Latch,
        notify: ?tools.Notify,
    ) error{Interrupted}!?Converter.Output {
        const source = entry.match(request.source, accept) orelse return null;
        var diagnostics: Diagnostics = .{};
        var input: Converter.Input = .{ .request = request, .to = entry.to };
        input.request.source = source;
        return entry.convert(entry.ctx, arena, about, input, abort, &diagnostics) catch |err| {
            const aborted = if (abort) |latch| latch.isSet() else false;
            if (err == error.Interrupted and aborted) return error.Interrupted;
            converterFailed(notify, entry.*, err, &diagnostics);
            return null;
        };
    }

    pub fn turnEnd(
        self: *const Registry,
        about: tools.Context.Metadata,
        notify: ?tools.Notify,
    ) void {
        self.dispatchVoid("turn_end", .{about}, notify);
    }

    /// Runs the `agent_stop` hooks for the agent `agent_id`.
    pub fn agentStop(self: *const Registry, agent_id: []const u8) void {
        for (self.hooks) |hook| if (hook.agent_stop) |stop| stop(hook.ctx, agent_id);
    }

    pub fn hasChangeDirectory(self: *const Registry) bool {
        return self.has("change_directory");
    }

    pub fn changeDirectory(
        self: *const Registry,
        about: tools.Context.Metadata,
        change: DirectoryChange,
        abort: ?*const Latch,
        notify: ?tools.Notify,
    ) void {
        self.dispatchVoid("change_directory", .{ about, change, abort }, notify);
    }

    pub fn hasSurfaceView(self: *const Registry) bool {
        return self.has("surface_view");
    }

    pub fn surfaceView(
        self: *const Registry,
        about: tools.Context.Metadata,
        change: SurfaceViewChange,
        abort: ?*const Latch,
        notify: ?tools.Notify,
    ) void {
        self.dispatchVoid("surface_view", .{ about, change, abort }, notify);
    }

    /// Renders string arguments whose JSON Schema declares `contentMediaType`
    /// as MIME-bundled code parts, with remaining arguments as `application/json`.
    fn renderMediaTypeArgs(
        arena: Allocator,
        parameters_json: []const u8,
        args_json: []const u8,
    ) Allocator.Error!?tools.RenderedCall {
        if (std.mem.find(u8, parameters_json, "contentMediaType") == null) return null;
        const schema_val = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            parameters_json,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const props_val = switch (schema_val) {
            .object => |obj| obj.get("properties") orelse return null,
            else => return null,
        };
        const props = switch (props_val) {
            .object => |obj| obj,
            else => return null,
        };
        const args_val = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            args_json,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const args_obj = switch (args_val) {
            .object => |obj| obj,
            else => return null,
        };

        var parts: std.ArrayList(tools.content.Part) = .empty;
        var rest: std.json.ObjectMap = .empty;
        var first_code: ?[]const u8 = null;
        const multi = args_obj.count() > 1;

        var it = args_obj.iterator();
        while (it.next()) |kv| {
            if (mediaTypeForArg(props, kv.key_ptr.*, kv.value_ptr.*)) |media| {
                if (first_code == null) first_code = media.text;
                try parts.append(arena, .{
                    .title = if (multi) try tools.content.titleOf(arena, kv.key_ptr.*) else null,
                    .bundle = try textBundle(arena, media.mime, media.text),
                });
            } else {
                try rest.put(arena, kv.key_ptr.*, kv.value_ptr.*);
            }
        }
        if (parts.items.len == 0) return null;

        const summary_text = if (rest.count() > 0) blk: {
            const rest_json = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = rest }, .{});
            try parts.append(arena, .{
                .bundle = try textBundle(arena, "application/json", rest_json),
            });
            break :blk rest_json;
        } else firstLineSummary(first_code orelse "");

        return .{
            .summary = try tools.content.text(arena, summary_text),
            .body = parts.items,
        };
    }

    const MediaArg = struct {
        mime: []const u8,
        text: []const u8,
    };

    fn mediaTypeForArg(props: std.json.ObjectMap, key: []const u8, value: std.json.Value) ?MediaArg {
        const text = switch (value) {
            .string => |s| s,
            else => return null,
        };
        const prop_val = props.get(key) orelse return null;
        const prop = switch (prop_val) {
            .object => |obj| obj,
            else => return null,
        };
        if (prop.get("type")) |kind| switch (kind) {
            .string => |s| if (!std.mem.eql(u8, s, "string")) return null,
            else => return null,
        };
        const mime_val = prop.get("contentMediaType") orelse return null;
        const mime = switch (mime_val) {
            .string => |s| if (s.len > 0) s else return null,
            else => return null,
        };
        return .{ .mime = mime, .text = text };
    }

    fn textBundle(arena: Allocator, mime: []const u8, text: []const u8) Allocator.Error!tools.content.Bundle {
        return .{ .entries = try arena.dupe(tools.content.Bundle.Entry, &.{
            .{ .mime = mime, .value = .{ .text = text } },
        }) };
    }

    fn firstLineSummary(text: []const u8) []const u8 {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const nl = std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len;
        const line = std.mem.trimEnd(u8, trimmed[0..nl], " \t\r");
        return line[0..@min(line.len, 80)];
    }

    fn beginHook(comptime event: []const u8, hook: Hook) trace.Span {
        return trace.beginWith("hook." ++ event, hook.name);
    }

    fn failed(
        notify: ?tools.Notify,
        hook: Hook,
        comptime function: []const u8,
        err: anyerror,
        diagnostics: ?*const Diagnostics,
    ) void {
        const sink = notify orelse return;
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        const detail = if (diagnostics) |d| d.message() else "";
        writer.print(
            "the hook {s} failed in " ++ function ++ ": {s}",
            .{ hook.name, if (detail.len > 0) detail else @errorName(err) },
            // ziglint-ignore: Z026
        ) catch {};
        sink.send(sink.ctx, .err, writer.buffered());
    }

    fn converterFailed(
        notify: ?tools.Notify,
        entry: Converter,
        err: anyerror,
        diagnostics: ?*const Diagnostics,
    ) void {
        const sink = notify orelse return;
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        const detail = if (diagnostics) |d| d.message() else "";
        writer.print(
            "the converter {s} failed: {s}",
            .{ entry.name, if (detail.len > 0) detail else @errorName(err) },
            // ziglint-ignore: Z026
        ) catch {};
        sink.send(sink.ctx, .err, writer.buffered());
    }

    /// Collects tools, hooks, converters, and attachment providers (seeded with built-ins).
    /// Uses `arena` for storage; registered values must outlive the built `Registry`.
    pub const Builder = struct {
        arena: Allocator,
        tools: Tools = .empty,
        hooks: std.ArrayList(Hook) = .empty,
        converters: std.ArrayList(Converter) = .empty,
        attachment_providers: std.ArrayList(*const AttachmentProvider) = .empty,

        pub fn init(arena: Allocator) Allocator.Error!Builder {
            var builder: Builder = .{ .arena = arena, .tools = (try builtin(arena)).tools };
            try builder.attachment_providers.append(arena, &file_attachment.provider);
            return builder;
        }

        /// Registers a tool. Replacing an existing name chains the prior tool
        /// via `previous`.
        pub fn register(self: *Builder, tool: Tool) Allocator.Error!void {
            _ = try self.registerMutable(tool);
        }

        /// Returns the registered tool for configuration before the registry is used.
        pub fn registerMutable(self: *Builder, tool: Tool) Allocator.Error!*Tool {
            const kept = try self.arena.create(Tool);
            kept.* = tool;
            const slot = try self.tools.getOrPut(self.arena, kept.name);
            kept.previous = if (slot.found_existing) slot.value_ptr.* else null;
            slot.value_ptr.* = kept;
            return kept;
        }

        pub fn hook(self: *Builder, added: Hook) Allocator.Error!void {
            try self.hooks.append(self.arena, added);
        }

        pub fn converter(self: *Builder, added: Converter) Allocator.Error!void {
            try self.converters.append(self.arena, added);
        }

        pub fn attachmentProvider(self: *const Builder, name: []const u8) ?*const AttachmentProvider {
            for (self.attachment_providers.items) |entry| {
                if (std.mem.eql(u8, entry.name, name)) return entry;
            }
            return null;
        }

        pub fn attachmentProviderByPrefix(self: *const Builder, prefix: []const u8) ?*const AttachmentProvider {
            for (self.attachment_providers.items) |entry| {
                if (std.mem.eql(u8, entry.prefix, prefix)) return entry;
            }
            return null;
        }

        /// Registers an attachment provider. Returns `DuplicateName` when `name`
        /// already exists and `replace` is false, or `DuplicatePrefix` when
        /// `prefix` collides with another provider.
        pub fn registerAttachmentProvider(
            self: *Builder,
            added: AttachmentProvider,
            replace: bool,
        ) error{ OutOfMemory, DuplicateName, DuplicatePrefix }!*const AttachmentProvider {
            var replace_index: ?usize = null;
            for (self.attachment_providers.items, 0..) |entry, i| {
                if (std.mem.eql(u8, entry.name, added.name)) {
                    if (!replace) return error.DuplicateName;
                    replace_index = i;
                } else if (std.mem.eql(u8, entry.prefix, added.prefix)) {
                    return error.DuplicatePrefix;
                }
            }
            const kept = try self.arena.create(AttachmentProvider);
            kept.* = added;
            if (replace_index) |i| {
                self.attachment_providers.items[i] = kept;
            } else {
                try self.attachment_providers.append(self.arena, kept);
            }
            return kept;
        }

        /// Valid until the next registration.
        pub fn registry(self: *const Builder) Registry {
            return .{
                .tools = self.tools,
                .hooks = self.hooks.items,
                .converters = self.converters.items,
                .attachment_providers = self.attachment_providers.items,
            };
        }
    };
};

const testing = std.testing;

const Notices = struct {
    texts: std.ArrayList([]const u8) = .empty,

    fn notify(self: *Notices) tools.Notify {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, _: tools.Notify.Level, text: []const u8) void {
        const self: *Notices = @ptrCast(@alignCast(ctx));
        self.texts.append(testing.allocator, testing.allocator.dupe(u8, text) catch return) catch return;
    }

    fn deinit(self: *Notices) void {
        for (self.texts.items) |text| testing.allocator.free(text);
        self.texts.deinit(testing.allocator);
        self.* = undefined;
    }
};

fn shout(tool: *const Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    _ = ctx;
    return tools.plainResult(arena, arena.print("{s}!{s}", .{ tool.name, args_json }) catch "", false);
}

test "the built-in registry has all built-in tools and runs them" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("a.txt", "hello\n");

    var registry: Registry = try .builtin(testing.allocator);
    defer registry.deinit(testing.allocator);
    try testing.expectEqual(tools.builtin.len, registry.tools.count());
    try testing.expectEqualStrings("read", (try registry.definitions(dir.arena())).keys()[0]);
    try testing.expectEqual(null, registry.find("nope"));
    const args = try dir.arena().print("{{\"path\":\"{s}\"}}", .{path});
    const result = registry.call(dir.context(), dir.arena(), "read", args);
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.find(u8, result.text, "hello") != null);
    try testing.expect(registry.call(dir.context(), dir.arena(), "nope", "{}").is_error);
}

test "a registered tool is listed after the built-in ones and runs" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(
        .{ .name = "shout", .description = "Shouts.", .parameters_json = "{\"type\":\"object\"}", .execute = shout },
    );
    const registry = builder.registry();

    const definitions = try registry.definitions(dir.arena());
    try testing.expectEqual(tools.builtin.len + 1, definitions.count());
    try testing.expectEqualStrings("shout", definitions.keys()[tools.builtin.len]);
    try testing.expectEqualStrings("Shouts.", definitions.values()[tools.builtin.len].description);
    try testing.expectEqualStrings("shout!{}", registry.call(dir.context(), dir.arena(), "shout", "{}").text);
    // A tool without a form shows the raw arguments, as an unknown tool does.
    const shown = (try registry.renderCall(dir.arena(), .{}, "shout", "{\"a\":1}")).?;
    const plain = (try registry.renderCall(dir.arena(), .{}, "nope", "{\"a\":1}")).?;
    try testing.expectEqualStrings("{\"a\":1}", shown.summary[0].text);
    try testing.expectEqualStrings("{\"a\":1}", plain.summary[0].text);
}

test "renderCall renders contentMediaType string arguments as MIME parts and rest as JSON" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "eval_js",
        .description = "Runs JavaScript.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{" ++
            "\"code\":{\"type\":\"string\",\"contentMediaType\":\"text/javascript\"}," ++
            "\"timeout\":{\"type\":\"number\"}}}",
        .execute = shout,
    });
    const registry = builder.registry();

    const shown = (try registry.renderCall(
        dir.arena(),
        .{},
        "eval_js",
        "{\"code\":\"const x = 1;\",\"timeout\":5}",
    )).?;
    try testing.expectEqual(@as(usize, 2), shown.body.len);
    try testing.expectEqualStrings("code", shown.body[0].title.?.text);
    try testing.expectEqualStrings("text/javascript", shown.body[0].bundle.entries[0].mime);
    try testing.expectEqual(1, shown.body[0].bundle.entries.len);
    try testing.expectEqualStrings("const x = 1;", shown.body[0].bundle.entries[0].value.text);
    try testing.expectEqualStrings("application/json", shown.body[1].bundle.entries[0].mime);
    try testing.expectEqualStrings("{\"timeout\":5}", shown.body[1].bundle.entries[0].value.text);
    try testing.expectEqualStrings("{\"timeout\":5}", shown.summary[0].text);

    const code_only = (try registry.renderCall(
        dir.arena(),
        .{},
        "eval_js",
        "{\"code\":\"const y = 2;\\nreturn y;\"}",
    )).?;
    try testing.expectEqual(@as(usize, 1), code_only.body.len);
    try testing.expectEqual(null, code_only.body[0].title);
    try testing.expectEqualStrings("const y = 2;", code_only.summary[0].text);

    // Dynamic tools (such as MCP tools) go through the same schema path.
    const DynMock = struct {
        const Self = @This();
        tool: Tool = .{
            .name = "mcp__run",
            .description = "Runs Python.",
            .parameters_json = "{\"type\":\"object\",\"properties\":{" ++
                "\"script\":{\"type\":\"string\",\"contentMediaType\":\"text/x-python\"}}}",
            .execute = shout,
        },
        fn list(ptr: *anyopaque, arena: Allocator) Allocator.Error![]const *const Tool {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return arena.dupe(*const Tool, &.{&self.tool});
        }
        fn settle(_: *anyopaque, _: *Latch, _: std.Io.Duration) Registry.Settled {
            return .ready;
        }
    };
    var dyn: DynMock = .{};
    var dyn_registry = registry;
    dyn_registry.dynamic = .{ .ctx = &dyn, .list = DynMock.list, .settle = DynMock.settle };
    const mcp_shown = (try dyn_registry.renderCall(
        dir.arena(),
        .{},
        "mcp__run",
        "{\"script\":\"print(1)\"}",
    )).?;
    try testing.expectEqual(@as(usize, 1), mcp_shown.body.len);
    try testing.expectEqualStrings("text/x-python", mcp_shown.body[0].bundle.entries[0].mime);
    try testing.expectEqualStrings("print(1)", mcp_shown.body[0].bundle.entries[0].value.text);
}

fn countingRead(tool: *const Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    const count: *usize = @ptrCast(@alignCast(tool.ctx.?));
    count.* += 1;
    var result = tool.previous.?.execute(tool.previous.?, ctx, arena, args_json);
    result.text = arena.print("[{d}] {s}", .{ count.*, result.text }) catch result.text;
    return result;
}

test "a tool that replaces read keeps its place, runs in its stead and can run the tool it replaced" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("a.txt", "hello\n");
    const args = try dir.arena().print("{{\"path\":\"{s}\"}}", .{path});
    var count: usize = 0;

    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(
        .{
            .name = "read",
            .description = "Reads and counts.",
            .parameters_json = "{}",
            .ctx = &count,
            .execute = countingRead,
        },
    );
    try builder.register(
        .{
            .name = "read",
            .description = "Reads and counts twice.",
            .parameters_json = "{}",
            .ctx = &count,
            .execute = countingRead,
        },
    );
    const registry = builder.registry();

    try testing.expectEqual(tools.builtin.len, registry.tools.count());
    const definitions = try registry.definitions(dir.arena());
    try testing.expectEqualStrings("read", definitions.keys()[0]);
    try testing.expectEqualStrings("Reads and counts twice.", definitions.values()[0].description);
    const result = registry.call(dir.context(), dir.arena(), "read", args);
    try testing.expect(!result.is_error);
    try testing.expectEqual(2, count);
    // Each of the two replacements ran once and added its mark.
    try testing.expectStringStartsWith(result.text, "[2] [2] ");
    try testing.expect(std.mem.find(u8, result.text, "hello") != null);
    // The replacement has no form. The first read still has one.
    try testing.expect(registry.find("read").?.previous.?.previous.?.render_call != null);
}

/// Runs a call as a model call: `tool_call` runs with `.model`, then `execute`
/// and `tool_result` run when allowed. Tests only.
pub fn callAsModel(
    registry: *const Registry,
    ctx: tools.Context,
    arena: Allocator,
    name: []const u8,
    args_json: []const u8,
) tools.Result {
    if (!builtin_mod.is_test) @compileError("callAsModel is test only");
    const made: Call = .{
        .name = name,
        .id = ctx.call.call_id,
        .origin = .model,
        .args_json = args_json,
        .run = ctx.env.metadata,
        .abort = ctx.call.abort,
    };
    const notify: ?tools.Notify = if (ctx.runtime) |*rt| rt.asNotify() else null;
    if (registry.checkCall(notify, arena, made)) |blocked| return blocked;
    if (ctx.call.abort.isSet()) return tools.plainResult(arena, "not run: aborted by user", true);
    const result = registry.execute(ctx, arena, made, registry.find(name));
    return registry.changeResult(notify, arena, made, result);
}

const TestHook = struct {
    blocked: usize = 0,
    step_ended: usize = 0,
    ended: usize = 0,

    fn hook(self: *TestHook) Hook {
        return .{
            .name = "test",
            .ctx = self,
            .step_start = before,
            .step_end = stepEnd,
            .tool_call = check,
            .tool_result = change,
            .turn_end = end,
        };
    }

    fn before(_: ?*anyopaque, arena: Allocator, prompt: *Prompt, _: *Diagnostics) anyerror!void {
        const first = prompt.sections[0];
        const lines = try std.mem.concat(arena, []const u8, &.{ first.lines, &.{"Be kind."} });
        prompt.sections = try arena.dupe(system_prompt.Section, &.{.{ .name = first.name, .lines = lines }});
    }

    fn stepEnd(ctx: ?*anyopaque, _: tools.Context.Metadata, _: *Diagnostics) anyerror!void {
        const self: *TestHook = @ptrCast(@alignCast(ctx.?));
        self.step_ended += 1;
    }

    fn check(ctx: ?*anyopaque, _: Allocator, call: Call) anyerror!?[]const u8 {
        const self: *TestHook = @ptrCast(@alignCast(ctx.?));
        if (std.mem.eql(u8, call.name, "bash")) {
            self.blocked += 1;
            return "bash is not allowed here";
        }
        return null;
    }

    fn change(_: ?*anyopaque, arena: Allocator, call: Call, result: *tools.Result) anyerror!void {
        result.text = try arena.print("{s} said: {s}", .{ call.name, result.text });
    }

    fn end(ctx: ?*anyopaque, _: tools.Context.Metadata, _: *Diagnostics) anyerror!void {
        const self: *TestHook = @ptrCast(@alignCast(ctx.?));
        self.ended += 1;
    }
};

const BrokenHook = struct {
    ran: usize = 0,

    fn tool(self: *BrokenHook) Tool {
        return .{ .name = "count", .description = "", .parameters_json = "{}", .ctx = self, .execute = count };
    }

    fn count(tool_: *const Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
        const self: *BrokenHook = @ptrCast(@alignCast(tool_.ctx.?));
        self.ran += 1;
        return tools.plainResult(arena, "secret", false);
    }

    fn before(_: ?*anyopaque, _: Allocator, prompt: *Prompt, _: *Diagnostics) anyerror!void {
        prompt.sections = &.{};
        return error.Broken;
    }

    fn check(_: ?*anyopaque, _: Allocator, _: Call) anyerror!?[]const u8 {
        return error.Broken;
    }

    fn change(_: ?*anyopaque, _: Allocator, _: Call, result: *tools.Result) anyerror!void {
        result.text = "half done";
        return error.Broken;
    }

    fn stepEnd(_: ?*anyopaque, _: tools.Context.Metadata, diagnostics: *Diagnostics) anyerror!void {
        diagnostics.set("the step is gone");
        return error.Broken;
    }

    fn end(_: ?*anyopaque, _: tools.Context.Metadata, diagnostics: *Diagnostics) anyerror!void {
        diagnostics.set("the turn is gone");
        return error.Broken;
    }

    const hook: Hook = .{ .name = "broken", .step_start = before, .step_end = stepEnd, .turn_end = end };
    const guard: Hook = .{ .name = "guard", .tool_call = check };
    const redact: Hook = .{ .name = "redact", .tool_result = change };

    fn interrupted(_: ?*anyopaque, _: Allocator, _: Call) anyerror!?[]const u8 {
        return error.Interrupted;
    }

    fn timedOut(_: ?*anyopaque, _: Allocator, _: Call) anyerror!?[]const u8 {
        return error.TimedOut;
    }

    /// Allows the call, as the user interrupts it.
    fn allowLate(ctx: ?*anyopaque, _: Allocator, _: Call) anyerror!?[]const u8 {
        const dir: *tools.TestDir = @ptrCast(@alignCast(ctx.?));
        dir.abort.set(dir.tmp.io);
        return null;
    }
};

test "a call that was interrupted while its hooks ran does not start" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var counted: BrokenHook = .{};
    var later: TestHook = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(counted.tool());
    try builder.hook(.{ .name = "late", .ctx = &dir, .tool_call = BrokenHook.allowLate });
    try builder.hook(later.hook());
    const result = builder.registry().call(dir.context(), dir.arena(), "count", "{}");
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("not run: aborted by user", result.text);
    try testing.expectEqual(0, counted.ran);
}

test "aborted call skips tool_call hooks and interrupted hook emits no notice" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    const notify_sink = notices.notify();
    var ctx = dir.context();
    ctx.runtime = tools.Runtime.fromNotify(&notify_sink);

    var counted: BrokenHook = .{};
    var seen: TestHook = .{};
    var skipped: Registry.Builder = try .init(dir.arena());
    try skipped.register(.{
        .name = "bash",
        .description = "",
        .parameters_json = "{}",
        .ctx = &counted,
        .execute = BrokenHook.count,
    });
    try skipped.hook(seen.hook());
    dir.abort.set(testing.io);
    const pre_aborted = skipped.registry().call(ctx, dir.arena(), "bash", "{}");
    try testing.expect(pre_aborted.is_error);
    try testing.expectEqualStrings("not run: aborted by user", pre_aborted.text);
    try testing.expectEqual(0, counted.ran);
    try testing.expectEqual(0, seen.blocked);
    try testing.expectEqual(0, notices.texts.items.len);

    dir.abort.reset();
    var interrupted: Registry.Builder = try .init(dir.arena());
    try interrupted.register(counted.tool());
    try interrupted.hook(.{ .name = "guard", .tool_call = BrokenHook.interrupted });
    const mid_aborted = interrupted.registry().call(ctx, dir.arena(), "count", "{}");
    try testing.expect(mid_aborted.is_error);
    try testing.expectEqualStrings("not run: aborted by user", mid_aborted.text);
    try testing.expectEqual(0, counted.ran);
    try testing.expectEqual(0, notices.texts.items.len);

    var timed: Registry.Builder = try .init(dir.arena());
    try timed.register(counted.tool());
    try timed.hook(.{ .name = "slow", .tool_call = BrokenHook.timedOut });
    const expired = timed.registry().call(ctx, dir.arena(), "count", "{}");
    try testing.expect(expired.is_error);
    try testing.expectEqualStrings("not run: the hook slow failed in tool_call", expired.text);
    try testing.expectEqual(0, counted.ran);
    try testing.expectEqual(1, notices.texts.items.len);
    try testing.expectEqualStrings("the hook slow failed in tool_call: TimedOut", notices.texts.items[0]);
}

test "a hook changes the prompt of a request, blocks a call, changes a result and runs when a turn ends" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var state: TestHook = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{ .name = "shout", .description = "", .parameters_json = "{}", .execute = shout });
    try builder.hook(state.hook());
    const registry = builder.registry();

    const prompt = registry.stepStart(
        dir.arena(),
        .{ .sections = &.{.{ .name = "jig", .lines = &.{"system."} }} },
        null,
    );
    try testing.expectEqualDeep(&[_][]const u8{ "system.", "Be kind." }, prompt.sections[0].lines);

    try testing.expect(registry.hasStepEnd());
    registry.stepEnd(.{}, null);
    try testing.expectEqual(1, state.step_ended);

    const blocked = registry.call(
        dir.context(),
        dir.arena(),
        "bash",
        "{\"command\":\"touch made\",\"cwd\":\".\",\"timeout\":5}",
    );
    try testing.expect(blocked.is_error);
    // The reason is all that the caller gets: no hook changes it, and the tool did not run.
    try testing.expectEqualStrings("bash is not allowed here", blocked.text);
    try testing.expectEqual(1, state.blocked);

    try testing.expectEqualStrings(
        "shout said: shout!{}",
        callAsModel(&registry, dir.context(), dir.arena(), "shout", "{}").text,
    );
    try testing.expectEqualStrings("shout!{}", registry.call(dir.context(), dir.arena(), "shout", "{}").text);

    registry.turnEnd(.{}, null);
    try testing.expectEqual(1, state.ended);
}

test "hooks run in registration order while failing request/end hooks emit notices" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    var first: TestHook = .{};
    var last: TestHook = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{ .name = "shout", .description = "", .parameters_json = "{}", .execute = shout });
    try builder.hook(first.hook());
    try builder.hook(BrokenHook.hook);
    try builder.hook(last.hook());
    const registry = builder.registry();
    const notify_sink = notices.notify();
    var ctx = dir.context();
    ctx.runtime = tools.Runtime.fromNotify(&notify_sink);

    const prompt = registry.stepStart(
        dir.arena(),
        .{ .sections = &.{.{ .name = "jig", .lines = &.{"system."} }} },
        notices.notify(),
    );
    try testing.expectEqualDeep(&[_][]const u8{ "system.", "Be kind.", "Be kind." }, prompt.sections[0].lines);

    try testing.expectEqualStrings(
        "shout said: shout said: shout!{}",
        callAsModel(&registry, ctx, dir.arena(), "shout", "{}").text,
    );

    // The first hook that blocks ends the search.
    try testing.expect(registry.call(ctx, dir.arena(), "bash", "{}").is_error);
    try testing.expectEqual(1, first.blocked);
    try testing.expectEqual(0, last.blocked);

    registry.stepEnd(.{}, notices.notify());
    try testing.expectEqual(1, first.step_ended);
    try testing.expectEqual(1, last.step_ended);

    registry.turnEnd(.{}, notices.notify());
    try testing.expectEqual(1, first.ended);
    try testing.expectEqual(1, last.ended);

    const want = [_][]const u8{
        "the hook broken failed in step_start: Broken",
        "the hook broken failed in step_end: the step is gone",
        "the hook broken failed in turn_end: the turn is gone",
    };
    try testing.expectEqual(want.len, notices.texts.items.len);
    for (want, notices.texts.items) |expected, text| try testing.expectEqualStrings(expected, text);
}

test "failing tool_call hook blocks call while failing tool_result withholds result" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    var counted: BrokenHook = .{};
    var later: TestHook = .{};
    const notify_sink = notices.notify();
    var ctx = dir.context();
    ctx.runtime = tools.Runtime.fromNotify(&notify_sink);

    var guarded: Registry.Builder = try .init(dir.arena());
    try guarded.register(counted.tool());
    try guarded.hook(BrokenHook.guard);
    try guarded.hook(later.hook());
    const blocked = guarded.registry().call(ctx, dir.arena(), "count", "{\"key\":\"sk-1\"}");
    try testing.expect(blocked.is_error);
    try testing.expectEqualStrings("not run: the hook guard failed in tool_call", blocked.text);
    try testing.expectEqual(0, counted.ran);

    var redacted: Registry.Builder = try .init(dir.arena());
    try redacted.register(counted.tool());
    try redacted.hook(BrokenHook.redact);
    try redacted.hook(later.hook());
    const withheld = callAsModel(&redacted.registry(), ctx, dir.arena(), "count", "{}");
    try testing.expect(withheld.is_error);
    // Neither the raw result nor what the hook left half done gets out, and the tool ran once.
    try testing.expectEqualStrings("the result is withheld: the hook redact failed in tool_result", withheld.text);
    try testing.expectEqualStrings(withheld.text, withheld.body[0].bundle.plain().?);
    try testing.expectEqual(1, counted.ran);

    // The detail of the error can hold the arguments or the result, so the notice leaves it out.
    const want = [_][]const u8{
        "the hook guard failed in tool_call: Broken",
        "the hook redact failed in tool_result: Broken",
    };
    try testing.expectEqual(want.len, notices.texts.items.len);
    for (want, notices.texts.items) |expected, text| try testing.expectEqualStrings(expected, text);
}

const Coming = struct {
    tools: []const *const Tool,
    settled: bool = false,

    fn dynamic(self: *Coming) Dynamic {
        return .{ .ctx = self, .list = list, .settle = settle };
    }

    fn list(ctx: *anyopaque, _: Allocator) Allocator.Error![]const *const Tool {
        const self: *Coming = @ptrCast(@alignCast(ctx));
        return self.tools;
    }

    fn settle(ctx: *anyopaque, _: *Latch, _: std.Io.Duration) Registry.Settled {
        const self: *Coming = @ptrCast(@alignCast(ctx));
        self.settled = true;
        return .ready;
    }
};

test "dynamic tools append after static tools without shadowing existing names" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const remote: Tool = .{
        .name = "work__search",
        .description = "Finds.",
        .parameters_json = "{}",
        .execute = shout,
    };
    const clash: Tool = .{
        .name = "read",
        .description = "Not the read tool.",
        .parameters_json = "{}",
        .execute = shout,
    };
    var coming: Coming = .{ .tools = &.{ &remote, &clash } };
    var registry: Registry = try .builtin(dir.arena());
    registry.dynamic = coming.dynamic();

    const definitions = try registry.definitions(dir.arena());
    try testing.expectEqual(tools.builtin.len + 1, definitions.count());
    try testing.expectEqualStrings("work__search", definitions.keys()[tools.builtin.len]);
    try testing.expect(!std.mem.eql(u8, clash.description, definitions.get("read").?.description));
    try testing.expectEqualStrings(
        "work__search!{}",
        registry.call(dir.context(), dir.arena(), "work__search", "{}").text,
    );
    try testing.expect(registry.find("read") != &clash);
    var abort: Latch = .{};
    try testing.expectEqual(.ready, registry.settle(&abort, .fromSeconds(1)));
    try testing.expect(coming.settled);
}

test "launch preserves each initial value after a state-only step" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    const Fixture = struct {
        fn step(_: *const Tool, _: tools.Context, _: Allocator, _: []const u8, state: ?[]const u8) tools.Result {
            const input = state orelse return .{ .text = "", .has_result = false, .next = "false" };
            if (std.mem.eql(u8, input, "false")) return .{ .text = "", .details_json = "false", .next = "1" };
            if (std.mem.eql(u8, input, "1")) return .{ .text = "more", .details_json = "0", .next = "2" };
            return .{ .text = "done", .details_json = "42" };
        }
    };
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "launch",
        .description = "Launch",
        .parameters_json = "{\"type\":\"object\"}",
        .background = true,
        .advance = Fixture.step,
    });
    const registry = builder.registry();
    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var ctx = dir.context();
    try testing.expect(registry.call(ctx, arena, "launch", "{}").is_error);
    ctx.runtime = .{ .direct_jobs = &jobs };
    try testing.expectEqualStrings(
        "42",
        registry.call(ctx, arena, "launch", "{\"background\":false}").details_json,
    );
    try testing.expectEqualStrings(
        "{\"job\":1,\"result\":false}",
        registry.call(ctx, arena, "launch", "{}").details_json,
    );
    try testing.expectEqualStrings(
        "{\"job\":2}",
        registry.call(ctx, arena, "launch", "{\"background\":true}").details_json,
    );
    for (1..3) |id| {
        const waited = registry.call(ctx, arena, "job__wait", try arena.print("{{\"id\":{d},\"timeout\":5}}", .{id}));
        try testing.expect(std.mem.find(u8, waited.details_json, "\"result\":42") != null);
    }
    for ([_][]const u8{
        "false",
        "0",
        "\"\"",
        "null",
        "[]",
        "{}",
        "{\"job\":9}",
        "{\"recipients\":[{\"job\":2}]}",
    }) |value| {
        try testing.expectEqualStrings(
            try arena.print("{{\"job\":3,\"result\":{s}}}", .{value}),
            try tools.Jobs.Response.launchEnvelope(arena, value, 3),
        );
    }
}

test "unicode-escaped background arguments route to background and strip the flag" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const Echo = struct {
        fn run(_: *const Tool, ctx: tools.Context, a: Allocator, args_json: []const u8) tools.Result {
            const bg = if (ctx.call.background) "true" else "false";
            return tools.plainResult(a, a.print("bg={s} args={s}", .{ bg, args_json }) catch "", false);
        }
    };

    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "bg_echo",
        .description = "Echoes args.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"integer\"}}}",
        .background = true,
        .execute = Echo.run,
    });
    try builder.register(.{
        .name = "fg_only",
        .description = "Foreground only.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"integer\"}}}",
        .background = false,
        .execute = Echo.run,
    });
    const registry = builder.registry();

    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var ctx = dir.context();
    ctx.runtime = .{ .direct_jobs = &jobs };

    const fg = registry.call(ctx, arena, "bg_echo", "{\"\\u0062ackground\":false,\"a\":1}");
    try testing.expect(!fg.is_error);
    try testing.expectEqualStrings("bg=false args={\"a\":1}", fg.text);

    const bg = registry.call(ctx, arena, "bg_echo", "{\"\\u0062ackground\":true,\"a\":2}");
    try testing.expect(!bg.is_error);
    try testing.expect(std.mem.find(u8, bg.text, "job 1") != null);
    const waited = registry.call(ctx, arena, "job__wait", "{\"id\":1,\"timeout\":5}");
    try testing.expect(!waited.is_error);
    try testing.expect(std.mem.find(u8, waited.text, "bg=true args={\"a\":2}") != null);

    const refused = registry.call(ctx, arena, "fg_only", "{\"\\u0062ackground\":true,\"a\":3}");
    try testing.expect(refused.is_error);
}

fn stubComplete(
    _: ?*anyopaque,
    _: Allocator,
    _: tools.Env,
    _: []const u8,
    _: ?*const Latch,
    _: *Diagnostics,
) anyerror!CompleteResult {
    return .{};
}

test "attachment providers enforce unique names and prefixes and allow replacement" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var builder: Registry.Builder = try .init(arena_state.allocator());

    try testing.expect(builder.registry().hasCompletableAttachment());
    try testing.expect(builder.registry().attachmentProvider("file") != null);
    const first = try builder.registerAttachmentProvider(.{
        .name = "task",
        .prefix = "#",
        .description = "Tasks",
        .complete = stubComplete,
    }, false);
    try testing.expectError(error.DuplicateName, builder.registerAttachmentProvider(.{
        .name = "task",
        .prefix = "!",
        .complete = stubComplete,
    }, false));
    try testing.expectError(error.DuplicatePrefix, builder.registerAttachmentProvider(.{
        .name = "other",
        .prefix = "#",
        .complete = stubComplete,
    }, false));
    const replaced = try builder.registerAttachmentProvider(.{
        .name = "task",
        .prefix = "#",
        .description = "Updated tasks",
        .icon = "file",
        .base = first,
        .complete = stubComplete,
    }, true);
    try testing.expectEqual(first, replaced.base.?);
    try testing.expectEqualStrings("Updated tasks", builder.registry().attachmentProvider("task").?.description);
    try testing.expect(builder.registry().hasCompletableAttachment());

    const advertised = try builder.registry().advertisedAttachments(testing.allocator);
    defer {
        for (advertised) |entry| {
            testing.allocator.free(entry.name);
            testing.allocator.free(entry.prefix);
            if (entry.description.len > 0) testing.allocator.free(entry.description);
            if (entry.icon) |icon| testing.allocator.free(icon);
        }
        testing.allocator.free(advertised);
    }
    try testing.expectEqual(@as(usize, 2), advertised.len);
    try testing.expectEqualStrings("file", advertised[0].name);
    try testing.expectEqualStrings("@", advertised[0].prefix);
    try testing.expectEqualStrings("task", advertised[1].name);
    try testing.expectEqualStrings("#", advertised[1].prefix);
    try testing.expectEqualStrings("file", advertised[1].icon.?);
    try testing.expect(advertised[1].can_complete);
    try testing.expect(!advertised[1].can_resolve);
}
