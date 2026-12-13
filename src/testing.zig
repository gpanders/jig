//! Test helpers: scripted provider recording requests, blocking event log and
//! queue watchdog.

const builtin = @import("builtin");
const std = @import("std");

const protocol = @import("protocol/protocol.zig");
const provider = @import("providers/provider.zig");
const Latch = @import("base/Latch.zig");

const test_options = @import("test_options");

/// Directory of compiled tree-sitter test grammars, or empty when built with `-Dtree-sitter=false`.
pub const grammars_dir = test_options.grammars_dir;

/// An allocator that fails only the allocation at `fail_index`. Later
/// allocations succeed, so code that ignores the failure keeps running.
pub const FailOnce = struct {
    child: std.mem.Allocator,
    fail_index: usize,
    index: usize = 0,
    failed: bool = false,

    pub fn allocator(self: *FailOnce) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.fail_index) {
            self.failed = true;
            return null;
        }
        return self.child.rawAlloc(len, alignment, ret);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, len, ret);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, len, ret);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret);
    }
};

pub const Sim = @import("testing/Sim.zig");
pub const GuardAllocator = @import("testing/GuardAllocator.zig");

/// How long a test waits for an event before it fails.
const event_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };

/// A provider that plays one step per request and keeps a copy of each request.
pub const Scripted = struct {
    io: std.Io,
    arena_state: std.heap.ArenaAllocator,
    steps: []const Step,
    requests: std.ArrayList(Request) = .empty,
    /// The steps that a request took.
    taken: std.DynamicBitSetUnmanaged = .{},
    released: std.Io.Event = .unset,
    /// Requests can come from several tasks at once.
    lock: std.Io.Mutex = .init,

    pub const StreamingCall = struct {
        id: []const u8,
        name: []const u8,
        deltas: []const []const u8 = &.{},
        delta_delay_ms: i64 = 0,
    };

    pub const Step = struct {
        thinking: []const []const u8 = &.{},
        text: []const []const u8 = &.{},
        streaming_calls: []const StreamingCall = &.{},
        /// Wait for `release` after `streaming_calls` and before `calls`.
        hold_before_calls: bool = false,
        calls: []const provider.ToolCall = &.{},
        usage: ?provider.Usage = null,
        state: ?provider.State = null,
        /// Before sending deltas, wait for this event.
        gate: ?*std.Io.Event = null,
        /// After the deltas, wait for `release`.
        hold: bool = false,
        /// After the deltas, wait for the abort signal and fail with `error.Aborted`.
        wait_for_abort: bool = false,
        fail: ?provider.StreamError = null,
        /// Whether `fail` is marked retryable on diagnostics.
        retryable: bool = false,
        /// Optional server `Retry-After` wait in milliseconds.
        retry_after_ms: ?u64 = null,
        /// The detail the provider reports.
        detail: []const u8 = "",
        finish: provider.Finish = .stop,
        /// Takes only a request whose first user message ends with this
        /// text. Null takes any request.
        prompt: ?[]const u8 = null,
    };

    pub const Request = struct {
        system: []const u8,
        messages: []const provider.Message,
        tools: []const []const u8,
        tool_descriptions: []const []const u8 = &.{},
        model: []const u8,
        /// The model's name in the provider's API.
        id: []const u8,
        level: protocol.Level,
        max_output: ?u32 = null,
        warm: bool = false,
        at_ns: i96 = 0,
        /// The index of the step that answered it. Null when no step did.
        step: ?usize,
    };

    pub fn init(io: std.Io, steps: []const Step) Scripted {
        return .{ .io = io, .arena_state = .init(std.testing.allocator), .steps = steps };
    }

    pub fn deinit(self: *Scripted) void {
        self.arena_state.deinit();
        self.* = undefined;
    }

    pub fn asProvider(self: *Scripted) provider.Provider {
        return .{ .ctx = self, .streamFn = stream };
    }

    /// How many requests came so far, from any task.
    pub fn count(self: *Scripted) usize {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.requests.items.len;
    }

    /// Waits until `n` requests came, from any task.
    pub fn waitForCount(self: *Scripted, n: usize) !void {
        for (0..10_000) |_| {
            if (self.count() >= n) return;
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
        return self.timedOut();
    }

    /// Waits until a request came for step `index`.
    pub fn waitForStep(self: *Scripted, index: usize) !void {
        for (0..10_000) |_| {
            if (self.answered(index) != null) return;
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
        return self.timedOut();
    }

    /// Prints each request that came, with its step and the last line of its first prompt.
    fn timedOut(self: *Scripted) error{Timeout} {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        std.debug.print("the wait timed out after {d} requests\n", .{self.requests.items.len});
        for (self.requests.items, 0..) |request, index| {
            const first: []const u8 = for (request.messages) |message| switch (message) {
                .user => |prompt| break prompt.text,
                else => {},
            } else "";
            const trimmed = std.mem.trimEnd(u8, first, "\n");
            const last_line = trimmed[if (std.mem.findScalarLast(u8, trimmed, '\n')) |at| at + 1 else 0..];
            std.debug.print("  request {d}: step {?d}, prompt \"{s}\", {d} messages\n", .{
                index,
                request.step,
                last_line,
                request.messages.len,
            });
        }
        return error.Timeout;
    }

    /// The request that step `index` answered.
    pub fn answered(self: *Scripted, index: usize) ?Request {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        for (self.requests.items) |request| if (request.step == index) return request;
        return null;
    }

    /// Lets every step that holds continue.
    pub fn release(self: *Scripted) void {
        self.released.set(self.io);
    }

    fn stream(
        ctx: *anyopaque,
        request: provider.Request,
        out: provider.StreamSink,
        abort: *Latch,
        diagnostics: *provider.Diagnostics,
    ) provider.StreamError!provider.Finish {
        const self: *Scripted = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.io);
        const index = self.take(request) catch |err| {
            self.lock.unlock(self.io);
            return err;
        };
        self.record(request, index) catch |err| {
            self.lock.unlock(self.io);
            return err;
        };
        self.lock.unlock(self.io);
        const step = self.steps[index orelse return diagnostics.fail("the script has no step for this request", .{})];
        if (step.gate) |event| event.waitUncancelable(self.io);
        for (step.thinking) |delta| out.thinkingDelta(delta);
        for (step.text) |delta| out.textDelta(delta);
        for (step.streaming_calls) |sc| {
            out.toolCallStart(sc.id, sc.name);
            for (sc.deltas) |delta| {
                if (sc.delta_delay_ms > 0) {
                    self.io.sleep(.fromMilliseconds(sc.delta_delay_ms), .awake) catch return error.Aborted;
                }
                out.toolCallDelta(sc.id, delta);
            }
        }
        if (step.hold_before_calls) {
            self.released.waitUncancelable(self.io);
        }
        for (step.calls) |call| out.toolCall(call);
        if (step.usage) |usage| out.reportUsage(usage);
        if (step.state) |state| out.keepState(state);
        if (step.hold) {
            self.released.waitUncancelable(self.io);
        }
        if (step.wait_for_abort) {
            _ = abort.wait(self.io, .none);
            return error.Aborted;
        }
        diagnostics.print("{s}", .{step.detail});
        diagnostics.retryable = step.retryable;
        diagnostics.retry_after_ms = step.retry_after_ms;
        if (step.fail) |failure| {
            return failure;
        }
        return step.finish;
    }

    /// Marks the first step that takes `request` as taken.
    fn take(self: *Scripted, request: provider.Request) error{OutOfMemory}!?usize {
        const arena = self.arena_state.allocator();
        if (self.taken.bit_length < self.steps.len) try self.taken.resize(arena, self.steps.len, false);
        const first: []const u8 = for (request.messages) |message| switch (message) {
            .user => |prompt| break prompt.text,
            else => {},
        } else "";
        for (self.steps, 0..) |step, index| {
            if (self.taken.isSet(index)) continue;
            if (step.prompt) |prompt| if (!std.mem.endsWith(u8, first, prompt)) continue;
            self.taken.set(index);
            return index;
        }
        return null;
    }

    fn record(self: *Scripted, request: provider.Request, step: ?usize) error{OutOfMemory}!void {
        const arena = self.arena_state.allocator();
        const messages = try arena.alloc(provider.Message, request.messages.len);
        for (request.messages, messages) |message, *copy| copy.* = try copyMessage(arena, message);
        const names = try arena.alloc([]const u8, request.tools.count());
        const descs = try arena.alloc([]const u8, request.tools.count());
        for (request.tools.keys(), request.tools.values(), names, descs) |key, def, *name, *desc| {
            name.* = try arena.dupe(u8, key);
            desc.* = try arena.dupe(u8, def.description);
        }
        try self.requests.append(arena, .{
            .system = try arena.dupe(u8, request.system),
            .messages = messages,
            .tools = names,
            .tool_descriptions = descs,
            .model = try arena.dupe(u8, request.model.name),
            .id = try arena.dupe(u8, request.model.id),
            .level = request.level,
            .max_output = request.max_output,
            .warm = request.warm,
            .at_ns = std.Io.Clock.awake.now(self.io).nanoseconds,
            .step = step,
        });
    }

    fn copyMessage(arena: std.mem.Allocator, message: provider.Message) error{OutOfMemory}!provider.Message {
        return switch (message) {
            .user => |prompt| .{ .user = try prompt.dupe(arena) },
            .assistant => |assistant| blk: {
                const calls = try arena.alloc(provider.ToolCall, assistant.tool_calls.len);
                for (assistant.tool_calls, calls) |call, *copy| copy.* = try call.dupe(arena);
                break :blk .{ .assistant = .{
                    .text = try arena.dupe(u8, assistant.text),
                    .thinking = try arena.dupe(u8, assistant.thinking),
                    .tool_calls = calls,
                    .state = if (assistant.state) |state| try state.dupe(arena) else null,
                } };
            },
            .tool_result => |result| .{ .tool_result = .{
                .call_id = try arena.dupe(u8, result.call_id),
                .text = try arena.dupe(u8, result.text),
            } },
            .event => |event| .{ .event = try event.dupe(arena) },
            .summary => |text| .{ .summary = try arena.dupe(u8, text) },
        };
    }
};

/// True for the actions message, which the core sends to each UI that attaches.
pub fn isActionState(message: protocol.Message) bool {
    return message == .actions;
}

/// Returns true for session state and lifecycle notifications: agent updates,
/// the queue and active actions.
pub fn isState(message: protocol.Message) bool {
    return switch (message) {
        .actions, .agent_updated, .queued_prompt => true,
        else => false,
    };
}

/// Whether an agent runs, as its `agent_started` and `agent_updated` report it.
pub const State = enum { idle, running };

/// An agent's id and its run state.
pub const AgentRunState = struct { agent: []const u8, state: State };

/// The agent and the run state that `message` reports. Null for a message
/// that is not an agent message, and for an agent that has not run.
pub fn runStateOf(message: protocol.Message) ?AgentRunState {
    const snapshot = switch (message) {
        .agent_started, .agent_updated => |snapshot| snapshot,
        else => return null,
    };
    const state: State = if (snapshot.state.started_ms != null)
        .running
    else if (snapshot.state.ended != null)
        .idle
    else
        return null;
    return .{ .agent = snapshot.agent.id, .state = state };
}

/// The last run state of each agent, to find the messages that change it.
const Transitions = struct {
    seen: std.ArrayList(AgentRunState) = .empty,

    fn deinit(self: *Transitions, gpa: std.mem.Allocator) void {
        for (self.seen.items) |entry| gpa.free(entry.agent);
        self.seen.deinit(gpa);
        self.* = undefined;
    }

    /// The new run state of the agent in `message`, or null when `message`
    /// does not change it.
    fn change(self: *Transitions, gpa: std.mem.Allocator, message: protocol.Message) error{OutOfMemory}!?AgentRunState {
        const now = runStateOf(message) orelse return null;
        for (self.seen.items) |*entry| if (std.mem.eql(u8, entry.agent, now.agent)) {
            if (entry.state == now.state) return null;
            entry.state = now.state;
            return now;
        };
        const id = try gpa.dupe(u8, now.agent);
        errdefer gpa.free(id);
        try self.seen.append(gpa, .{ .agent = id, .state = now.state });
        return now;
    }
};

/// Whether `id` names a root agent.
fn isRoot(id: []const u8) bool {
    return std.mem.findScalar(u8, id, '/') == null;
}

/// Receives events and keeps them in arrival order. The test thread reads
/// `events`, which `collect` fills. Do not move it after the first event.
pub fn EventLog(comptime T: type) type {
    return struct {
        const Self = @This();

        io: std.Io,
        mutex: std.Io.Mutex = .init,
        incoming: std.ArrayList(T) = .empty,
        events: std.ArrayList(T) = .empty,
        incoming_agents: std.ArrayList(?[]const u8) = .empty,
        /// The subscribed agent of each event in `events`. Null for an
        /// event that names none, or that came through `sink`.
        agents: std.ArrayList(?[]const u8) = .empty,
        arrived: std.Io.Event = .unset,
        /// Drops the events it matches, except an agent message that
        /// changes its agent's run state.
        skip: ?*const fn (event: T) bool = null,
        transitions: Transitions = .{},
        /// Whether the other end closed the log's connection.
        hung_up: bool = false,

        pub const Tag = std.meta.Tag(T);

        pub const WaitError = error{ Timeout, HungUp };

        /// Marks the log's connection closed. Each wait then returns
        /// `error.HungUp`.
        pub fn hangUp(self: *Self) void {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.hung_up = true;
            }
            self.arrived.set(self.io);
        }

        pub fn deinit(self: *Self) void {
            self.collect();
            for (self.events.items) |event| event.deinit(std.testing.allocator);
            self.events.deinit(std.testing.allocator);
            self.incoming.deinit(std.testing.allocator);
            self.clearAgents();
            self.agents.deinit(std.testing.allocator);
            self.incoming_agents.deinit(std.testing.allocator);
            self.transitions.deinit(std.testing.allocator);
        }

        /// A sink of deliveries that keeps each event's agent in `agents`.
        pub fn deliveries(self: *Self) protocol.Sink(protocol.Delivery, .blocking) {
            comptime std.debug.assert(T == protocol.Message);
            return .{ .ctx = self, .sendFn = sendDelivery };
        }

        pub fn clearAgents(self: *Self) void {
            for (self.agents.items) |agent| if (agent) |name| std.testing.allocator.free(name);
            self.agents.clearRetainingCapacity();
        }

        pub fn sink(self: *Self) protocol.Sink(T, .blocking) {
            return self.nonblockingSink().mayBlock();
        }

        /// The sink of the log, where a sink that never waits is taken.
        pub fn nonblockingSink(self: *Self) protocol.Sink(T, .nonblocking) {
            return .{ .ctx = self, .sendFn = send };
        }

        /// Waits until `wanted` events with `tag` have arrived in total.
        pub fn waitFor(self: *Self, tag: Tag, wanted: usize) WaitError!void {
            return self.waitUntil(tag, wanted);
        }

        /// Waits until `wanted` events have arrived in total.
        pub fn waitForLen(self: *Self, wanted: usize) WaitError!void {
            return self.waitUntil(null, wanted);
        }

        /// Waits until `wanted` runs of root agents have ended in total.
        pub fn waitForRunEnds(self: *Self, wanted: usize) WaitError!void {
            return self.waitUntil(RunEndsQuery{ .id = null }, wanted);
        }

        /// Waits until `wanted` runs of agent `id` have ended in total.
        pub fn waitForRunEndsOf(self: *Self, id: []const u8, wanted: usize) WaitError!void {
            return self.waitUntil(RunEndsQuery{ .id = id }, wanted);
        }

        const RunEndsQuery = struct { id: ?[]const u8 };
        const StateQuery = struct { id: []const u8, state: State };

        pub fn waitForState(self: *Self, id: []const u8, state: State) WaitError!void {
            return self.waitUntil(StateQuery{ .id = id, .state = state }, 1);
        }

        /// The run state that the last agent message of agent `id`
        /// reported, or null before one came.
        pub fn lastState(self: *const Self, id: []const u8) ?State {
            var index = self.events.items.len;
            while (index > 0) {
                index -= 1;
                if (stateOf(self.events.items[index], id)) |state| return state;
            }
            return null;
        }

        /// The run states of agent `id`, in the order they changed.
        pub fn states(self: *const Self, arena: std.mem.Allocator, id: []const u8) error{OutOfMemory}![]const State {
            var out: std.ArrayList(State) = .empty;
            for (self.events.items) |event| {
                const state = stateOf(event, id) orelse continue;
                if (out.last() != state) try out.append(arena, state);
            }
            return out.items;
        }

        fn stateOf(event: T, id: []const u8) ?State {
            if (T != protocol.Message) return null;
            const now = runStateOf(event) orelse return null;
            return if (std.mem.eql(u8, now.agent, id)) now.state else null;
        }

        /// Counts events with a tag, all events for null, or run ends for
        /// a `RunEndsQuery`.
        fn waitUntil(self: *Self, query: anytype, wanted: usize) WaitError!void {
            const deadline = event_timeout.toDeadline(self.io);
            while (true) {
                // Reset before collecting so an event that arrives after the collect is not missed.
                self.arrived.reset();
                self.collect();
                const Query = @TypeOf(query);
                const have = if (Query == @TypeOf(null))
                    self.events.items.len
                else if (Query == StateQuery)
                    @intFromBool(self.lastState(query.id) == query.state)
                else if (Query == RunEndsQuery)
                    self.runEndsOf(query.id)
                else
                    self.count(query);
                if (have >= wanted) {
                    return;
                }
                if (self.isHungUp()) return error.HungUp;
                self.arrived.waitTimeout(self.io, deadline) catch |err| switch (err) {
                    // A spurious wakeup also reports a timeout.
                    error.Timeout => if (deadline.toDurationFromNow(self.io)) |left| {
                        if (left.raw.nanoseconds <= 0) {
                            return error.Timeout;
                        }
                    },
                    error.Canceled => unreachable,
                };
            }
        }

        fn isHungUp(self: *Self) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.hung_up;
        }

        pub fn count(self: *const Self, tag: Tag) usize {
            var total: usize = 0;
            for (self.events.items) |event| total += @intFromBool(event == tag);
            return total;
        }

        /// How many runs of root agents have ended so far.
        pub fn runEnds(self: *const Self) usize {
            return self.runEndsOf(null);
        }

        /// How many runs of agent `id`, or of root agents when null, have
        /// ended so far.
        pub fn runEndsOf(self: *const Self, id: ?[]const u8) usize {
            if (T != protocol.Message) return 0;
            var transitions: Transitions = .{};
            defer transitions.deinit(std.testing.allocator);
            var total: usize = 0;
            for (self.events.items) |event| {
                const now = (transitions.change(std.testing.allocator, event) catch @panic("OOM")) orelse continue;
                if (now.state != .idle) continue;
                const matches = if (id) |wanted| std.mem.eql(u8, now.agent, wanted) else isRoot(now.agent);
                total += @intFromBool(matches);
            }
            return total;
        }

        /// The tags of every event so far, in arrival order.
        pub fn tags(self: *const Self, arena: std.mem.Allocator) error{OutOfMemory}![]const Tag {
            const out = try arena.alloc(Tag, self.events.items.len);
            for (self.events.items, out) |event, *tag| tag.* = event;
            return out;
        }

        /// Every text delta so far, joined.
        pub fn text(self: *const Self, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (self.events.items) |event| switch (event) {
                .text_delta => |delta| try out.appendSlice(arena, delta),
                else => {},
            };
            return out.items;
        }

        /// Takes the events that arrived since the last collect.
        pub fn collect(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.events.appendSlice(std.testing.allocator, self.incoming.items) catch {
                for (self.incoming.items) |event| event.deinit(std.testing.allocator);
            };
            self.agents.appendSlice(std.testing.allocator, self.incoming_agents.items) catch {
                for (self.incoming_agents.items) |agent| if (agent) |name| std.testing.allocator.free(name);
            };
            self.incoming.clearRetainingCapacity();
            self.incoming_agents.clearRetainingCapacity();
        }

        fn sendDelivery(ctx: *anyopaque, delivery: protocol.Delivery) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const agent = if (delivery.agent) |name| std.testing.allocator.dupe(u8, name) catch return false else null;
            if (!self.keep(delivery.message, agent)) {
                if (agent) |name| std.testing.allocator.free(name);
                return false;
            }
            return true;
        }

        fn send(ctx: *anyopaque, event: T) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.keep(event, null);
        }

        /// Takes `event` and `agent`, or neither when it returns false.
        fn keep(self: *Self, event: T, agent: ?[]const u8) bool {
            self.mutex.lockUncancelable(self.io);
            const kept = if (T == protocol.Message)
                (self.transitions.change(std.testing.allocator, event) catch null) != null
            else
                false;
            if (!kept) if (self.skip) |skip| if (skip(event)) {
                self.mutex.unlock(self.io);
                event.deinit(std.testing.allocator);
                if (agent) |name| std.testing.allocator.free(name);
                return true;
            };
            {
                defer self.mutex.unlock(self.io);
                self.incoming_agents.append(std.testing.allocator, agent) catch return false;
                self.incoming.append(std.testing.allocator, event) catch {
                    _ = self.incoming_agents.pop();
                    return false;
                };
            }
            self.arrived.set(self.io);
            return true;
        }
    };
}

/// Closes a queue after a while, so a test that waits for an event fails and
/// does not hang.
pub fn Watchdog(comptime Queue: type) type {
    return struct {
        io: std.Io,
        future: std.Io.Future(void),

        const Self = @This();

        pub fn start(io: std.Io, queue: *Queue) !Self {
            return .{ .io = io, .future = try io.concurrent(closeLater, .{ io, queue }) };
        }

        pub fn stop(self: *Self) void {
            self.future.cancel(self.io);
        }

        fn closeLater(io: std.Io, queue: *Queue) void {
            io.sleep(.fromSeconds(10), .awake) catch return;
            queue.close(error.Closed);
        }
    };
}

/// A tool call for a scripted step.
pub fn toolCall(id: []const u8, name: []const u8, args_json: []const u8) provider.ToolCall {
    return .{ .id = id, .name = name, .args_json = args_json };
}

/// Runs a byte-slice fuzz target with a bounded input buffer and verifies at
/// compile time that every corpus entry fits within `max_len`.
pub fn fuzzBytes(
    comptime max_len: u32,
    comptime testOne: fn ([]const u8) anyerror!void,
    comptime corpus: []const []const u8,
) !void {
    const encoded = comptime blk: {
        var out: [corpus.len][]const u8 = undefined;
        for (corpus, 0..) |entry, i| {
            if (entry.len > max_len) {
                @compileError("fuzz corpus entry exceeds max_len");
            }
            const len: [4]u8 = @bitCast(std.mem.nativeToLittle(u32, @intCast(entry.len)));
            out[i] = &len ++ entry;
        }
        break :blk out;
    };
    const runner = struct {
        fn call(_: void, smith: *std.testing.Smith) anyerror!void {
            var buffer: [max_len]u8 = undefined;
            try testOne(buffer[0..smith.slice(&buffer)]);
        }
    }.call;
    try std.testing.fuzz({}, runner, .{ .corpus = &encoded });
}

/// Path to the installed `jig` binary for tests that spawn it.
pub fn builtJig(gpa: std.mem.Allocator, io: std.Io) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(
        io,
        test_options.jig_exe,
        gpa,
    );
}

/// Temporary directory under `/tmp` with a short canonical path so Unix domain
/// sockets inside it stay well below macOS's 104-byte `sun_path` limit
/// regardless of checkout depth.
pub const TempDir = struct {
    io: std.Io,
    dir: std.Io.Dir,
    path_buf: [256]u8 = undefined,
    path_len: usize = 0,

    var next_seq: std.atomic.Value(u64) = .init(0);

    pub fn init(io: std.Io) !TempDir {
        var raw_buf: [64]u8 = undefined;
        const seq = next_seq.fetchAdd(1, .monotonic);
        const raw = std.mem.print(&raw_buf, "/tmp/j-{d}-{d}", .{ std.c.getpid(), seq }) catch unreachable;
        // ziglint-ignore: Z026
        std.Io.Dir.cwd().deleteTree(io, raw) catch {};
        try std.Io.Dir.cwd().createDirPath(io, raw);
        errdefer std.Io.Dir.cwd().deleteTree(io, raw) catch {};
        var dir = try std.Io.Dir.cwd().openDir(io, raw, .{ .iterate = true });
        errdefer dir.close(io);
        var self: TempDir = .{ .io = io, .dir = dir };
        self.path_len = try dir.realPath(io, &self.path_buf);
        return self;
    }

    /// Canonical absolute path of the directory.
    pub fn path(self: *const TempDir) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// Builds an isolated environment map rooted at this directory, with
    /// `TMPDIR` and `XDG_RUNTIME_DIR` in a short `rt` subdirectory.
    pub fn env(self: *const TempDir, arena: std.mem.Allocator) !std.process.Environ.Map {
        const root = self.path();
        var environ: std.process.Environ.Map = .init(arena);
        for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME" }) |name| try environ.put(name, root);
        try self.dir.createDirPath(self.io, "rt");
        const rt = try std.Io.Dir.path.join(arena, &.{ root, "rt" });
        try environ.put("TMPDIR", rt);
        try environ.put("XDG_RUNTIME_DIR", rt);
        try environ.put("PATH", "/usr/bin:/bin");
        try environ.put("LC_ALL", "C");
        return environ;
    }

    pub fn cleanup(self: *TempDir) void {
        const io = self.io;
        self.dir.close(io);
        // ziglint-ignore: Z026
        std.Io.Dir.cwd().deleteTree(io, self.path()) catch {};
        self.* = undefined;
    }
};

test "TempDir creates a short canonical directory with isolated runtime env and cleans up" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try TempDir.init(std.testing.io);
    const root = try arena.dupe(u8, tmp.path());
    try std.testing.expect(root.len < 48);
    const environ = try tmp.env(arena);
    try std.testing.expectEqualStrings(root, environ.get("HOME").?);
    try std.testing.expectEqualStrings(environ.get("TMPDIR").?, environ.get("XDG_RUNTIME_DIR").?);
    tmp.cleanup();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, root, .{}));
}

test "a fuzz test without --fuzz runs each corpus input and an empty input" {
    if (builtin.fuzz) return error.SkipZigTest;
    const Inputs = struct {
        const Self = @This();

        seen: [3][]const u8 = undefined,
        len: usize = 0,

        fn one(self: *Self, smith: *std.testing.Smith) anyerror!void {
            self.seen[self.len] = smith.in.?;
            self.len += 1;
        }
    };

    var inputs: Inputs = .{};
    try std.testing.fuzz(&inputs, Inputs.one, .{ .corpus = &.{ "a", "bc" } });
    try std.testing.expectEqual(3, inputs.len);
    try std.testing.expectEqualStrings("a", inputs.seen[0]);
    try std.testing.expectEqualStrings("bc", inputs.seen[1]);
    try std.testing.expectEqualStrings("", inputs.seen[2]);
}

test {
    _ = @import("base/tripwire.zig");
}
