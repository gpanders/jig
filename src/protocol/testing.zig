//! Protocol test helpers: blocking event log, message state predicates, and
//! result fixtures.

const std = @import("std");

const protocol = @import("protocol.zig");

/// A PNG signature, a zero byte, and a byte that is not valid UTF-8, in Base64.
pub const result_png = "iVBORw0KGgoA/w==";

/// Results as JSON, in the form that a result is written.
pub const results = [_][]const u8{
    "{}",
    "{\"content\":{\"text\":\"\"}}",
    "{\"content\":{\"text\":\"{\\\"a\\\":1}\"}}",
    "{\"content\":{\"json\":null}}",
    "{\"content\":{\"json\":false}}",
    "{\"content\":{\"json\":0}}",
    "{\"content\":{\"json\":[]}}",
    "{\"content\":{\"json\":[{\"text\":\"a\"},{\"text\":\"b\"}]}}",
    "{\"content\":{\"json\":{\"image\":{\"media_type\":\"image/png\",\"data\":\"" ++ result_png ++ "\"}}}}",
    "{\"content\":{\"image\":{\"media_type\":\"image/png\",\"data\":\"" ++ result_png ++ "\"}}}",
    "{\"content\":{\"sequence\":[{\"text\":\"Before\"},{\"image\":{\"media_type\":\"image/png\",\"data\":\"" ++
        result_png ++ "\"}},{\"text\":\"After\"}]}}",
    "{\"details\":null}",
    "{\"details\":false}",
    "{\"details\":0}",
    "{\"details\":\"\"}",
    "{\"details\":{}}",
    "{\"details\":[]}",
    "{\"details\":{\"exit\":1,\"gone\":null}}",
    "{\"presentation\":false}",
    "{\"presentation\":{}}",
    "{\"presentation\":{\"body\":[]}}",
    "{\"presentation\":{\"icon\":\"search\",\"summary\":{\"text\":\"3 matches\",\"runs\":[{\"start\":0,\"len\":9}]}," ++
        "\"body\":[{\"title\":{\"text\":\"a\",\"runs\":[{\"start\":0,\"len\":1}]},\"bundle\":{}," ++
        "\"parts\":[{\"bundle\":{\"text/plain\":\"b\"}}]}]}}",
    "{\"content\":{\"text\":\"a\"},\"details\":1,\"presentation\":false}",
};

/// How long a test waits for an event before it fails.
const event_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };

/// True for the actions message, which the core sends to each UI that attaches.
pub fn isActionState(message: protocol.Message) bool {
    return message == .actions;
}

/// Returns true for session state and lifecycle notifications: agent updates,
/// the queue and active actions.
pub fn isState(message: protocol.Message) bool {
    return switch (message) {
        .actions, .agent_updated => true,
        .user_message, .post => isQueued(message),
        else => false,
    };
}

/// Whether `message` shows a prompt or a post that waits for its agent.
pub fn isQueued(message: protocol.Message) bool {
    return switch (message) {
        .user_message => |prompt| prompt.queued,
        .post => |post| post.queued,
        else => false,
    };
}

/// Whether an agent runs, as its `agent_started` and `agent_updated` report it.
pub const State = enum { idle, running };

/// An agent's id and its turn state.
pub const AgentTurnState = struct { agent: []const u8, state: State };

/// The agent and the turn state that `message` reports. Null for a message
/// that is not an agent message, and for an agent that has not run.
pub fn turnStateOf(message: protocol.Message) ?AgentTurnState {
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

/// The last turn state of each agent, to find the messages that change it.
const Transitions = struct {
    seen: std.ArrayList(AgentTurnState) = .empty,

    fn deinit(self: *Transitions, gpa: std.mem.Allocator) void {
        for (self.seen.items) |entry| gpa.free(entry.agent);
        self.seen.deinit(gpa);
        self.* = undefined;
    }

    /// The new turn state of the agent in `message`, or null when `message`
    /// does not change it.
    fn change(
        self: *Transitions,
        gpa: std.mem.Allocator,
        message: protocol.Message,
    ) error{OutOfMemory}!?AgentTurnState {
        const now = turnStateOf(message) orelse return null;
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
        /// changes its agent's turn state.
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
        pub fn deliveries(self: *Self) protocol.Sink(protocol.Delivery) {
            comptime std.debug.assert(T == protocol.Message);
            return .{ .ctx = self, .sendFn = sendDelivery };
        }

        pub fn clearAgents(self: *Self) void {
            for (self.agents.items) |agent| if (agent) |name| std.testing.allocator.free(name);
            self.agents.clearRetainingCapacity();
        }

        pub fn sink(self: *Self) protocol.Sink(T) {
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

        /// Waits until `wanted` turns of root agents have ended in total.
        pub fn waitForRunEnds(self: *Self, wanted: usize) WaitError!void {
            return self.waitUntil(RunEndsQuery{ .id = null }, wanted);
        }

        /// Waits until `wanted` turns of agent `id` have ended in total.
        pub fn waitForRunEndsOf(self: *Self, id: []const u8, wanted: usize) WaitError!void {
            return self.waitUntil(RunEndsQuery{ .id = id }, wanted);
        }

        /// Waits until `wanted` queued messages have arrived in total.
        pub fn waitForQueued(self: *Self, wanted: usize) WaitError!void {
            return self.waitUntil(QueuedQuery{}, wanted);
        }

        /// How many queued messages have arrived so far.
        pub fn countQueued(self: *const Self) usize {
            var total: usize = 0;
            for (self.events.items) |event| total += @intFromBool(isQueued(event));
            return total;
        }

        /// Waits until `wanted` events with `tag` that are not queued messages have arrived in total.
        pub fn waitForDelivered(self: *Self, tag: Tag, wanted: usize) WaitError!void {
            return self.waitUntil(DeliveredQuery{ .tag = tag }, wanted);
        }

        /// How many events with `tag` are not queued messages.
        pub fn countDelivered(self: *const Self, tag: Tag) usize {
            var total: usize = 0;
            for (self.events.items) |event| total += @intFromBool(event == tag and !isQueued(event));
            return total;
        }

        const QueuedQuery = struct {};
        const DeliveredQuery = struct { tag: Tag };
        const RunEndsQuery = struct { id: ?[]const u8 };
        const StateQuery = struct { id: []const u8, state: State };

        pub fn waitForState(self: *Self, id: []const u8, state: State) WaitError!void {
            return self.waitUntil(StateQuery{ .id = id, .state = state }, 1);
        }

        /// The turn state that the last agent message of agent `id`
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
            const now = turnStateOf(event) orelse return null;
            return if (std.mem.eql(u8, now.agent, id)) now.state else null;
        }

        /// Counts events with a tag, all events for null, or turn ends for
        /// a `RunEndsQuery`.
        fn waitUntil(self: *Self, query: anytype, wanted: usize) WaitError!void {
            const deadline = event_timeout.toDeadline(self.io);
            while (true) {
                self.arrived.reset();
                self.collect();
                const Query = @TypeOf(query);
                const have = if (Query == @TypeOf(null))
                    self.events.items.len
                else if (Query == StateQuery)
                    @intFromBool(self.lastState(query.id) == query.state)
                else if (Query == RunEndsQuery)
                    self.turnEndsOf(query.id)
                else if (Query == QueuedQuery)
                    self.countQueued()
                else if (Query == DeliveredQuery)
                    self.countDelivered(query.tag)
                else
                    self.count(query);
                if (have >= wanted) {
                    return;
                }
                if (self.isHungUp()) return error.HungUp;
                self.arrived.waitTimeout(self.io, deadline) catch |err| switch (err) {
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

        /// How many turns of root agents have ended so far.
        pub fn turnEnds(self: *const Self) usize {
            return self.turnEndsOf(null);
        }

        /// How many turns of agent `id`, or of root agents when null, have
        /// ended so far.
        pub fn turnEndsOf(self: *const Self, id: ?[]const u8) usize {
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

        /// The text of every reply so far, joined.
        pub fn text(self: *const Self, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (self.events.items) |event| switch (event) {
                .text_delta => |delta| try out.appendSlice(arena, delta),
                .reply => |reply| try out.appendSlice(arena, reply.text),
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
