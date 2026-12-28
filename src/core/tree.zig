//! The agents of one core. Each agent has a number, a parent and a state
//! machine. The root is agent 0. The user is above the root, so every agent is
//! below the user.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Agent = @import("Agent.zig");

/// The limits on the agents of a tree. Null means no limit.
pub const Limits = struct {
    /// The most children that may be busy at once.
    agents: ?u32 = null,
    /// The greatest depth of an agent. The root's depth is 0.
    depth: ?u32 = null,
};

pub const Spawned = enum {
    started,
    /// The tree is shutting down, or the parent is stopping.
    stopping,
    /// As many children as `Limits.agents` allows are busy.
    agent_limit,
    /// The new agent would be deeper than `Limits.depth` allows.
    depth_limit,
};

/// Why an agent may not send a message to another.
pub const Refusal = enum {
    /// The message goes to the agent that sends it.
    itself,
    /// An interrupt goes to an agent that is not below the sender.
    not_below,
    /// The recipient is stopping, or the tree is shutting down.
    stopping,
    /// The message wakes a quiescent child while as many children as
    /// `Limits.agents` allows are busy.
    agent_limit,
};

/// How a message affects its recipient.
pub const Send = struct {
    /// The message starts a turn when the recipient is idle.
    wakes: bool = false,
    /// The message ends the recipient's current step.
    interrupt: bool = false,
    /// The sender may send the message to itself.
    allow_self: bool = false,
};

/// A tree of agents. Each agent holds a `Node`, which the tree stores and
/// returns but never reads.
pub fn Tree(comptime Node: type) type {
    return struct {
        root: Entry,
        /// Every agent but the root, sorted by number.
        children: std.ArrayList(Entry) = .empty,
        /// Whether the tree is shutting down.
        stopping: bool = false,
        /// Counts the calls to `stop`.
        stops: u32 = 0,

        const Self = @This();

        const Entry = struct {
            number: u32,
            parent: ?u32,
            machine: Agent,
            node: Node,
            /// The value of `stops` at the call to `stop` that stopped it.
            stopped_by: u32 = 0,
        };

        /// A tree with only the root, which holds `root`. The root retries a
        /// request at most `max_retries` times.
        pub fn init(root: Node, max_retries: u8) Self {
            return .{ .root = .{
                .number = 0,
                .parent = null,
                .machine = .{ .max_retries = max_retries },
                .node = root,
            } };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.children.deinit(gpa);
            self.* = undefined;
        }

        /// Makes room for one more agent.
        pub fn reserve(self: *Self, gpa: Allocator) Allocator.Error!void {
            try self.children.ensureUnusedCapacity(gpa, 1);
        }

        /// Adds agent `number`, which holds `held`, below agent `above`, unless
        /// the tree or `above` is stopping or `limits` refuse it. The agent
        /// retries a request at most `max_retries` times. Needs the room that
        /// `reserve` makes.
        pub fn spawn(self: *Self, number: u32, above: u32, held: Node, limits: Limits, max_retries: u8) Spawned {
            if (self.stopping or self.agent(above).stopping) return .stopping;
            if (limits.depth) |limit| if (self.depth(above) >= limit) return .depth_limit;
            if (self.atAgentLimit(limits)) return .agent_limit;
            self.add(number, above, held, max_retries);
            return .started;
        }

        /// Adds agent `number`, which holds `held`, below agent `above`
        /// without checking limits. Needs the room that `reserve` makes.
        pub fn restore(self: *Self, number: u32, above: u32, held: Node, max_retries: u8) void {
            self.add(number, above, held, max_retries);
        }

        /// Removes agent `number`, which is quiescent and has no agents below it.
        pub fn remove(self: *Self, number: u32) void {
            assert(self.agent(number).quiescent());
            for (self.children.items) |*child| assert(child.parent != number);
            const at = self.find(number) orelse unreachable;
            _ = self.children.orderedRemove(at);
        }

        /// Whether as many children as `limits` allow are busy.
        pub fn atAgentLimit(self: *const Self, limits: Limits) bool {
            const limit = limits.agents orelse return false;
            return self.busyChildren() >= limit;
        }

        /// The number of agents other than the root that are not quiescent.
        pub fn busyChildren(self: *const Self) u32 {
            var busy: u32 = 0;
            for (self.children.items) |*child| busy += @intFromBool(!child.machine.quiescent());
            return busy;
        }

        /// The number of agents other than the root.
        pub fn count(self: *const Self) u32 {
            return @intCast(self.children.items.len);
        }

        /// The node of agent `number`.
        pub fn node(self: *const Self, number: u32) Node {
            return self.entry(number).node;
        }

        /// The node of agent `number`, or null when no agent has that number.
        pub fn get(self: *const Self, number: u32) ?Node {
            if (number == 0) return self.root.node;
            const at = self.find(number) orelse return null;
            return self.children.items[at].node;
        }

        /// The state machine of agent `number`.
        pub fn agent(self: *const Self, number: u32) *const Agent {
            return &self.entry(number).machine;
        }

        /// The number of the agent that started agent `number`. Null for the
        /// root.
        pub fn parent(self: *const Self, number: u32) ?u32 {
            return self.entry(number).parent;
        }

        /// The number of agents above agent `number`.
        pub fn depth(self: *const Self, number: u32) u32 {
            var result: u32 = 0;
            var each = self.parent(number);
            while (each) |above| : (each = self.parent(above)) result += 1;
            return result;
        }

        /// Whether agent `number` is below `above`. A null `above` is the user,
        /// who is above every agent.
        pub fn isBelow(self: *const Self, number: u32, above: ?u32) bool {
            const ancestor = above orelse return true;
            var each = self.parent(number);
            while (each) |candidate| : (each = self.parent(candidate)) {
                if (candidate == ancestor) return true;
            }
            return false;
        }

        /// Whether agent `number` and every agent below it are quiescent.
        pub fn subtreeQuiescent(self: *const Self, number: u32) bool {
            if (!self.agent(number).quiescent()) return false;
            for (self.children.items) |*child| {
                if (!child.machine.quiescent() and self.isBelow(child.number, number)) return false;
            }
            return true;
        }

        /// Advances agent `number` through `event` and appends its commands
        /// to `out`.
        pub fn handle(self: *Self, number: u32, event: Agent.Event, out: *Agent.Commands) void {
            self.entryMut(number).machine.handle(event, out);
        }

        /// Why agent `from` may not send a message to agent `to`, or null when
        /// it may. A null `from` is the user.
        pub fn refusal(self: *const Self, from: ?u32, to: u32, send: Send, limits: Limits) ?Refusal {
            if (from == to and !send.allow_self) return .itself;
            if (send.interrupt and from != to and !self.isBelow(to, from)) return .not_below;
            const recipient = self.agent(to);
            if (self.stopping or recipient.stopping) return .stopping;
            const starts = send.wakes and recipient.quiescent() and !recipient.waitsForPrompt();
            if (starts and to != 0 and self.atAgentLimit(limits)) return .agent_limit;
            return null;
        }

        /// Stops agent `number` and every busy agent below it. A null
        /// `number` is the user, so the stop reaches every busy agent. Passes
        /// over agents that are quiescent or already stopping. Returns the
        /// agents that it stopped. Each must still be interrupted.
        pub fn stop(self: *Self, number: ?u32) Stopped {
            self.stops += 1;
            var buffer: [Agent.max_commands]Agent.Command = undefined;
            var out: Agent.Commands = .initBuffer(&buffer);
            self.stopEntry(&self.root, number, &out);
            for (self.children.items) |*child| self.stopEntry(child, number, &out);
            assert(out.items.len == 0);
            return .{ .tree = self, .stops = self.stops, .index = 0 };
        }

        /// Refuses every later message. Stopping the agents is up to `stop`.
        pub fn shutdown(self: *Self) void {
            self.stopping = true;
        }

        /// The nodes of every agent, the root first, then by number.
        pub fn iterate(self: *const Self) Iterator {
            return .{ .tree = self, .index = 0 };
        }

        /// The nodes of every agent but the root, by number.
        pub fn iterateChildren(self: *const Self) Iterator {
            return .{ .tree = self, .index = 1 };
        }

        /// Guards against adding agents while their entries are borrowed.
        pub fn lockPointers(self: *Self) void {
            self.children.lockPointers();
        }

        pub fn unlockPointers(self: *Self) void {
            self.children.unlockPointers();
        }

        /// The agents that one call to `stop` stopped, by number.
        pub const Stopped = struct {
            tree: *const Self,
            stops: u32,
            index: usize,

            pub fn next(self: *Stopped) ?Node {
                assert(self.stops == self.tree.stops);
                const children = self.tree.children.items;
                while (self.index <= children.len) {
                    const at = self.index;
                    self.index += 1;
                    const each = if (at == 0) &self.tree.root else &children[at - 1];
                    if (each.stopped_by == self.stops) return each.node;
                }
                return null;
            }
        };

        pub const Iterator = struct {
            tree: *const Self,
            index: usize,

            pub fn next(self: *Iterator) ?Node {
                const at = self.index;
                if (at == 0) {
                    self.index = 1;
                    return self.tree.root.node;
                }
                if (at > self.tree.children.items.len) return null;
                self.index += 1;
                return self.tree.children.items[at - 1].node;
            }
        };

        fn stopEntry(self: *Self, each: *Entry, number: ?u32, out: *Agent.Commands) void {
            const below = number == each.number or self.isBelow(each.number, number);
            if (!below or each.machine.stopping or each.machine.quiescent()) return;
            each.machine.handle(.stop_requested, out);
            each.stopped_by = self.stops;
        }

        fn add(self: *Self, number: u32, above: u32, held: Node, max_retries: u8) void {
            assert(number != 0);
            assert(above == 0 or self.find(above) != null);
            const at = std.sort.lowerBound(Entry, self.children.items, number, orderEntry);
            assert(at == self.children.items.len or self.children.items[at].number != number);
            self.children.insertAssumeCapacity(at, .{
                .number = number,
                .parent = above,
                .machine = .{ .max_retries = max_retries },
                .node = held,
            });
        }

        fn entry(self: *const Self, number: u32) *const Entry {
            if (number == 0) return &self.root;
            return &self.children.items[self.find(number).?];
        }

        fn entryMut(self: *Self, number: u32) *Entry {
            if (number == 0) return &self.root;
            return &self.children.items[self.find(number).?];
        }

        fn find(self: *const Self, number: u32) ?usize {
            return std.sort.binarySearch(Entry, self.children.items, number, orderEntry);
        }

        fn orderEntry(number: u32, each: Entry) std.math.Order {
            return std.math.order(number, each.number);
        }
    };
}

const testing = std.testing;

const Test = Tree(u8);

fn spawnBusy(tree: *Test, number: u32, above: u32, limits: Limits) !Spawned {
    try tree.reserve(testing.allocator);
    const spawned = tree.spawn(number, above, @intCast(number), limits, 3);
    if (spawned == .started) {
        var buffer: [Agent.max_commands]Agent.Command = undefined;
        var out: Agent.Commands = .initBuffer(&buffer);
        tree.handle(number, .{ .prompted = 1 }, &out);
    }
    return spawned;
}

test "the root takes no heap memory" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.failing_allocator);
    try testing.expectEqual(0, tree.node(0));
    try testing.expectEqual(null, tree.parent(0));
    try testing.expect(tree.agent(0).quiescent());
}

test "agents are found by number whatever order they were added in" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 2, 0, .{});
    _ = try spawnBusy(&tree, 1, 0, .{});
    _ = try spawnBusy(&tree, 3, 2, .{});
    try testing.expectEqual(0, tree.parent(2));
    try testing.expectEqual(2, tree.parent(3));
    try testing.expectEqual(3, tree.node(3));
    try testing.expectEqual(0, tree.get(0));
    try testing.expectEqual(3, tree.get(3));
    try testing.expectEqual(null, tree.get(99));
    var each = tree.iterate();
    for ([_]u8{ 0, 1, 2, 3 }) |expected| try testing.expectEqual(expected, each.next().?);
    try testing.expectEqual(null, each.next());
}

test "an event advances only the state machine of the agent it names" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    try testing.expect(tree.agent(1).busy());
    try testing.expect(tree.agent(0).quiescent());
}

test "the user is above every agent, and an agent is below only its ancestors" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    _ = try spawnBusy(&tree, 2, 1, .{});
    _ = try spawnBusy(&tree, 3, 0, .{});
    for ([_]u32{ 0, 1, 2, 3 }) |number| try testing.expect(tree.isBelow(number, null));
    try testing.expect(tree.isBelow(2, 0));
    try testing.expect(tree.isBelow(2, 1));
    try testing.expect(!tree.isBelow(1, 1));
    try testing.expect(!tree.isBelow(1, 2));
    try testing.expect(!tree.isBelow(2, 3));
    try testing.expect(!tree.isBelow(0, 1));
}

test "an agent's depth is the number of agents above it" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    _ = try spawnBusy(&tree, 2, 1, .{});
    try testing.expectEqual(0, tree.depth(0));
    try testing.expectEqual(1, tree.depth(1));
    try testing.expectEqual(2, tree.depth(2));
}

test "a subtree is quiescent when every agent in it is" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    try testing.expect(tree.subtreeQuiescent(0));
    try tree.reserve(testing.allocator);
    tree.restore(1, 0, 1, 3);
    _ = try spawnBusy(&tree, 2, 1, .{});
    try tree.reserve(testing.allocator);
    tree.restore(3, 0, 3, 3);
    try testing.expect(tree.agent(0).quiescent());
    for ([_]u32{ 0, 1, 2 }) |number| try testing.expect(!tree.subtreeQuiescent(number));
    try testing.expect(tree.subtreeQuiescent(3));
}

test "a spawn below an agent at the depth limit is refused" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(.started, try spawnBusy(&tree, 1, 0, .{ .depth = 1 }));
    try testing.expectEqual(.depth_limit, try spawnBusy(&tree, 2, 1, .{ .depth = 1 }));
    try testing.expectEqual(1, tree.count());
}

test "a spawn is refused while as many children as the agent limit are busy" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(.started, try spawnBusy(&tree, 1, 0, .{ .agents = 2 }));
    try testing.expectEqual(.started, try spawnBusy(&tree, 2, 1, .{ .agents = 2 }));
    try testing.expect(tree.atAgentLimit(.{ .agents = 2 }));
    try testing.expectEqual(.agent_limit, try spawnBusy(&tree, 3, 0, .{ .agents = 2 }));
    try testing.expect(!tree.atAgentLimit(.{ .agents = 3 }));
    try testing.expect(!tree.atAgentLimit(.{}));
}

test "a restored agent is added without checking limits" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    try tree.reserve(testing.allocator);
    tree.restore(1, 0, 1, 3);
    try tree.reserve(testing.allocator);
    tree.restore(2, 1, 2, 3);
    try testing.expectEqual(2, tree.depth(2));
    try testing.expectEqual(2, tree.count());
}

fn expectStopped(stopped: Test.Stopped, expected: []const u8) !void {
    var each = stopped;
    for (expected) |number| try testing.expectEqual(number, each.next().?);
    try testing.expectEqual(null, each.next());
}

test "stopping an agent stops it and every busy agent below it" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    _ = try spawnBusy(&tree, 2, 1, .{});
    _ = try spawnBusy(&tree, 3, 2, .{});
    _ = try spawnBusy(&tree, 4, 0, .{});
    try expectStopped(tree.stop(1), &.{ 1, 2, 3 });
    for ([_]u32{ 1, 2, 3 }) |number| try testing.expect(tree.agent(number).stopping);
    try testing.expect(!tree.agent(4).stopping);
}

test "a stop passes over quiescent agents and agents that are already stopping" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    _ = try spawnBusy(&tree, 2, 1, .{});
    try tree.reserve(testing.allocator);
    try testing.expectEqual(.started, tree.spawn(3, 1, 3, .{}, 3));
    try expectStopped(tree.stop(2), &.{2});
    try expectStopped(tree.stop(1), &.{1});
    try expectStopped(tree.stop(1), &.{});
}

test "the user's stop reaches every busy agent" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    _ = try spawnBusy(&tree, 2, 1, .{});
    try expectStopped(tree.stop(null), &.{ 1, 2 });
}

test "a message may go to any other agent, and an interrupt only to an agent below" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    _ = try spawnBusy(&tree, 2, 0, .{});
    try testing.expectEqual(null, tree.refusal(1, 2, .{}, .{}));
    try testing.expectEqual(null, tree.refusal(2, 0, .{}, .{}));
    try testing.expectEqual(.itself, tree.refusal(1, 1, .{}, .{}));
    try testing.expectEqual(null, tree.refusal(1, 1, .{ .allow_self = true }, .{}));
    try testing.expectEqual(.not_below, tree.refusal(1, 2, .{ .interrupt = true }, .{}));
    try testing.expectEqual(null, tree.refusal(0, 2, .{ .interrupt = true }, .{}));
    try testing.expectEqual(null, tree.refusal(null, 2, .{ .interrupt = true }, .{}));
}

test "a message that wakes a quiescent child is refused at the agent limit" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    try tree.reserve(testing.allocator);
    try testing.expectEqual(.started, tree.spawn(2, 0, 2, .{}, 3));
    try testing.expectEqual(.agent_limit, tree.refusal(0, 2, .{ .wakes = true }, .{ .agents = 1 }));
    try testing.expectEqual(null, tree.refusal(0, 2, .{}, .{ .agents = 1 }));
    try testing.expectEqual(null, tree.refusal(0, 1, .{ .wakes = true }, .{ .agents = 1 }));
    try testing.expectEqual(null, tree.refusal(1, 0, .{ .wakes = true }, .{ .agents = 1 }));
}

test "a message to a child held after a stop is not refused at the agent limit" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    try tree.reserve(testing.allocator);
    try testing.expectEqual(.started, tree.spawn(2, 0, 2, .{}, 3));
    var buffer: [Agent.max_commands]Agent.Command = undefined;
    var out: Agent.Commands = .initBuffer(&buffer);
    tree.handle(2, .{ .hold = true }, &out);
    tree.handle(2, .event_added, &out);
    try expectStopped(tree.stop(2), &.{2});
    tree.handle(2, .{ .interrupt = .stop }, &out);
    try testing.expect(tree.agent(2).quiescent());
    try testing.expectEqual(null, tree.refusal(0, 2, .{ .wakes = true }, .{ .agents = 1 }));
}

test "a stopping agent refuses messages, and after shutdown every agent does" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    _ = try spawnBusy(&tree, 2, 0, .{});
    try expectStopped(tree.stop(1), &.{1});
    try testing.expectEqual(.stopping, tree.refusal(0, 1, .{}, .{}));
    try testing.expectEqual(null, tree.refusal(0, 2, .{}, .{}));
    tree.shutdown();
    try testing.expect(tree.stopping);
    try testing.expectEqual(.stopping, tree.refusal(null, 0, .{}, .{}));
}

test "stopping an idle agent with held or pausing input succeeds and leaves stop_jobs for interrupt" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    try tree.reserve(testing.allocator);
    try testing.expectEqual(.started, tree.spawn(1, 0, 1, .{}, 3));
    try tree.reserve(testing.allocator);
    try testing.expectEqual(.started, tree.spawn(2, 0, 2, .{}, 3));
    try tree.reserve(testing.allocator);
    try testing.expectEqual(.started, tree.spawn(3, 0, 3, .{}, 3));

    var buffer: [Agent.max_commands]Agent.Command = undefined;
    var out: Agent.Commands = .initBuffer(&buffer);
    tree.handle(1, .{ .hold = true }, &out);
    tree.handle(1, .{ .prompted = 1 }, &out);
    tree.handle(2, .{ .hold = true }, &out);
    tree.handle(2, .event_added, &out);
    tree.handle(3, .pause_for_restart, &out);
    tree.handle(3, .{ .prompted = 1 }, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);

    try expectStopped(tree.stop(null), &.{ 1, 2, 3 });
    for ([_]u32{ 1, 2, 3 }) |number| {
        out.clearRetainingCapacity();
        tree.handle(number, .{ .interrupt = .stop }, &out);
        try testing.expectEqualDeep(&[_]Agent.Command{ .stop_jobs, .quiesced }, out.items);
        try testing.expect(tree.agent(number).quiescent());
    }
}

test "a removed agent leaves the tree and the others keep their parents" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    for ([_]u32{ 0, 1, 0 }, 1..) |above, number| {
        try tree.reserve(testing.allocator);
        try testing.expectEqual(.started, tree.spawn(@intCast(number), above, @intCast(number), .{}, 3));
    }
    tree.remove(2);
    tree.remove(1);
    try testing.expectEqual(1, tree.count());
    try testing.expectEqual(null, tree.get(1));
    try testing.expectEqual(null, tree.get(2));
    try testing.expectEqual(3, tree.get(3));
    try testing.expectEqual(0, tree.parent(3));
}

test "a spawn below a stopping parent or after shutdown is refused" {
    var tree: Test = .init(0, 3);
    defer tree.deinit(testing.allocator);
    _ = try spawnBusy(&tree, 1, 0, .{});
    try expectStopped(tree.stop(1), &.{1});
    try testing.expectEqual(.stopping, try spawnBusy(&tree, 2, 1, .{}));
    try testing.expectEqual(@as(u32, 1), tree.count());

    tree.shutdown();
    try testing.expectEqual(.stopping, try spawnBusy(&tree, 2, 0, .{}));
    try testing.expectEqual(@as(u32, 1), tree.count());
}
