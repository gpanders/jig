//! The agents of one core. Each agent has a number, a parent and a state
//! machine. The root is agent 0 and has no parent. Agents stay in the tree
//! until the core ends.

const std = @import("std");

const Agent = @import("Agent.zig");

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Tree = @This();

root: Agent,
/// Every agent but the root, sorted by number.
children: std.ArrayList(Entry) = .empty,

const Entry = struct {
    number: u32,
    parent: u32,
    machine: Agent = .{},
};

/// A tree with only the root. Each agent retries a request at most
/// `max_retries` times.
pub fn init(max_retries: u8) Tree {
    return .{ .root = .{ .max_retries = max_retries } };
}

pub fn deinit(self: *Tree, gpa: Allocator) void {
    self.children.deinit(gpa);
    self.* = undefined;
}

/// Makes room for one more agent.
pub fn reserve(self: *Tree, gpa: Allocator) Allocator.Error!void {
    try self.children.ensureUnusedCapacity(gpa, 1);
}

/// Adds agent `number` below agent `above`. It retries a request at most
/// `max_retries` times. Needs the room that `reserve` makes.
pub fn add(self: *Tree, number: u32, above: u32, max_retries: u8) void {
    assert(number != 0);
    assert(above == 0 or self.find(above) != null);
    const at = std.sort.lowerBound(Entry, self.children.items, number, orderEntry);
    assert(at == self.children.items.len or self.children.items[at].number != number);
    self.children.insertAssumeCapacity(at, .{
        .number = number,
        .parent = above,
        .machine = .{ .max_retries = max_retries },
    });
}

/// The state machine of agent `number`.
pub fn agent(self: *const Tree, number: u32) *const Agent {
    if (number == 0) return &self.root;
    return &self.children.items[self.find(number).?].machine;
}

/// The number of the agent that started agent `number`. Null for the root.
pub fn parent(self: *const Tree, number: u32) ?u32 {
    if (number == 0) return null;
    return self.children.items[self.find(number).?].parent;
}

/// Advances agent `number` through `event` and appends its commands to `out`.
pub fn handle(self: *Tree, number: u32, event: Agent.Event, out: *Agent.Commands) void {
    self.machine(number).handle(event, out);
}

fn machine(self: *Tree, number: u32) *Agent {
    if (number == 0) return &self.root;
    return &self.children.items[self.find(number).?].machine;
}

fn find(self: *const Tree, number: u32) ?usize {
    return std.sort.binarySearch(Entry, self.children.items, number, orderEntry);
}

fn orderEntry(number: u32, entry: Entry) std.math.Order {
    return std.math.order(number, entry.number);
}

const testing = std.testing;

test "agents are found by number whatever order they were added in" {
    var tree: Tree = .init(3);
    defer tree.deinit(testing.allocator);
    try tree.reserve(testing.allocator);
    tree.add(2, 0, 3);
    try tree.reserve(testing.allocator);
    tree.add(1, 0, 3);
    try tree.reserve(testing.allocator);
    tree.add(3, 2, 3);
    try testing.expectEqual(null, tree.parent(0));
    try testing.expectEqual(0, tree.parent(1));
    try testing.expectEqual(0, tree.parent(2));
    try testing.expectEqual(2, tree.parent(3));
}

test "the root takes no heap memory" {
    var tree: Tree = .init(3);
    defer tree.deinit(testing.failing_allocator);
    try testing.expect(tree.agent(0).quiescent());
    try testing.expectEqual(null, tree.parent(0));
}

test "an event advances only the state machine of the agent it names" {
    var tree: Tree = .init(3);
    defer tree.deinit(testing.allocator);
    try tree.reserve(testing.allocator);
    tree.add(1, 0, 3);
    var buffer: [Agent.max_commands]Agent.Command = undefined;
    var out: Agent.Commands = .initBuffer(&buffer);
    tree.handle(1, .{ .prompted = 1 }, &out);
    try testing.expect(out.items.len > 0);
    try testing.expect(tree.agent(1).busy());
    try testing.expect(!tree.agent(0).busy());
    try testing.expect(tree.agent(0).quiescent());
}
