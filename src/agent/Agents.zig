//! The agents of a tree, the root first. The first few take no heap memory, so
//! the list can always hold the root.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Agent = @import("Scheduler.zig").Agent;

const Agents = @This();

const inline_count = 8;

first: [inline_count]*Agent,
storage: std.heap.BufferFirstAllocator,
list: std.ArrayList(*Agent),
/// The list's memory can be in `first`, so the value must stay where `init`
/// put it.
pinned: *const Agents,

/// Starts the list with the root, `first_agent`. The list takes more memory from `fallback`
/// once it holds more than fit inline.
pub fn init(self: *Agents, fallback: Allocator, first_agent: *Agent) void {
    self.* = .{ .first = undefined, .storage = undefined, .list = .empty, .pinned = self };
    self.storage = .init(std.mem.sliceAsBytes(&self.first), fallback);
    self.list.ensureTotalCapacityPrecise(self.allocator(), inline_count) catch unreachable;
    assert(self.storage.fixed_buffer_allocator.ownsPtr(@ptrCast(self.list.items.ptr)));
    self.list.appendAssumeCapacity(first_agent);
}

pub fn deinit(self: *Agents) void {
    self.list.deinit(self.allocator());
    self.* = undefined;
}

pub fn root(self: *const Agents) *Agent {
    assert(self.pinned == self);
    return self.list.items[0];
}

/// All agents, the root first.
pub fn all(self: *const Agents) []const *Agent {
    assert(self.pinned == self);
    assert(self.list.items.len > 0);
    return self.list.items;
}

pub fn add(self: *Agents, agent: *Agent) Allocator.Error!void {
    assert(std.mem.findScalar(*Agent, self.list.items, agent) == null);
    try self.list.append(self.allocator(), agent);
}

/// Removes `agent`, which must not be the root. The root stays first.
pub fn remove(self: *Agents, agent: *Agent) void {
    assert(self.pinned == self);
    const index = std.mem.findScalar(*Agent, self.list.items, agent).?;
    assert(index > 0);
    _ = self.list.swapRemove(index);
}

/// The only allocator for `list`. Passing any other allocator would free
/// memory in `first` on the heap.
fn allocator(self: *Agents) Allocator {
    assert(self.pinned == self);
    return self.storage.allocator();
}

test "the root takes no heap memory" {
    var root_agent: Agent = .{ .session = null };
    var agents: Agents = undefined;
    agents.init(testing.failing_allocator, &root_agent);
    defer agents.deinit();
    try testing.expectEqual(&root_agent, agents.root());
}

test "the root stays first when subagents are removed" {
    var nodes: [20]Agent = @splat(.{ .session = null });
    var agents: Agents = undefined;
    agents.init(testing.allocator, &nodes[0]);
    defer agents.deinit();
    for (nodes[1..]) |*node| try agents.add(node);
    try testing.expectEqual(nodes.len, agents.all().len);

    agents.remove(&nodes[1]);
    agents.remove(&nodes[19]);
    agents.remove(&nodes[7]);
    try testing.expectEqual(nodes.len - 3, agents.all().len);
    try testing.expectEqual(&nodes[0], agents.root());
}

test "a full inline list reports running out of memory" {
    var nodes: [9]Agent = @splat(.{ .session = null });
    var agents: Agents = undefined;
    agents.init(testing.failing_allocator, &nodes[0]);
    defer agents.deinit();
    for (nodes[1..8]) |*node| try agents.add(node);
    try testing.expectError(error.OutOfMemory, agents.add(&nodes[8]));
    try testing.expectEqual(8, agents.all().len);
}
