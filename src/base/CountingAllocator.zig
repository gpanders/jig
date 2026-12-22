//! An allocator that counts what it is asked for: how many allocations, how
//! many bytes, and how many bytes are alive at once.

const std = @import("std");
const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;

const CountingAllocator = @This();

child: Allocator,
allocations: std.atomic.Value(u64) = .init(0),
frees: std.atomic.Value(u64) = .init(0),
/// Every byte requested since the last reset, including bytes since freed.
bytes: std.atomic.Value(u64) = .init(0),
live: std.atomic.Value(u64) = .init(0),
peak: std.atomic.Value(u64) = .init(0),

pub const Counts = struct {
    allocations: u64,
    frees: u64,
    bytes: u64,
    peak: u64,
};

/// The counts are atomic because jig allocates on more than one task.
pub fn init(child: Allocator) CountingAllocator {
    return .{ .child = child };
}

pub fn allocator(self: *CountingAllocator) Allocator {
    return .{ .ptr = self, .vtable = &vtable };
}

pub fn counts(self: *const CountingAllocator) Counts {
    return .{
        .allocations = self.allocations.load(.monotonic),
        .frees = self.frees.load(.monotonic),
        .bytes = self.bytes.load(.monotonic),
        .peak = self.peak.load(.monotonic),
    };
}

pub fn reset(self: *CountingAllocator) void {
    const child = self.child;
    self.* = .{ .child = child };
}

const vtable: Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
    const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
    _ = self.allocations.fetchAdd(1, .monotonic);
    _ = self.bytes.fetchAdd(len, .monotonic);
    const live = self.live.fetchAdd(len, .monotonic) + len;
    _ = self.peak.fetchMax(live, .monotonic);
    return memory;
}

fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
    const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
    if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
    self.countResize(memory.len, new_len);
    return true;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
    const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
    self.countResize(memory.len, new_len);
    return moved;
}

fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
    const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
    self.child.rawFree(memory, alignment, ret_addr);
    _ = self.frees.fetchAdd(1, .monotonic);
    _ = self.live.fetchSub(memory.len, .monotonic);
}

fn countResize(self: *CountingAllocator, old_len: usize, new_len: usize) void {
    if (new_len > old_len) {
        const grown = new_len - old_len;
        _ = self.bytes.fetchAdd(grown, .monotonic);
        const live = self.live.fetchAdd(grown, .monotonic) + grown;
        _ = self.peak.fetchMax(live, .monotonic);
    } else {
        _ = self.live.fetchSub(old_len - new_len, .monotonic);
    }
}

const testing = std.testing;

test "the counts follow allocations and frees" {
    var counting: CountingAllocator = .init(testing.allocator);
    const gpa = counting.allocator();

    const first = try gpa.alloc(u8, 100);
    const second = try gpa.alloc(u8, 50);
    try testing.expectEqual(2, counting.counts().allocations);
    try testing.expectEqual(150, counting.counts().bytes);
    try testing.expectEqual(150, counting.counts().peak);

    gpa.free(first);
    gpa.free(second);
    try testing.expectEqual(2, counting.counts().frees);
}

test "reset forgets the counts but keeps the child" {
    var counting: CountingAllocator = .init(testing.allocator);
    const gpa = counting.allocator();
    const memory = try gpa.alloc(u8, 10);
    gpa.free(memory);

    counting.reset();
    try testing.expectEqual(0, counting.counts().allocations);
    try testing.expectEqual(0, counting.counts().frees);

    const again = try counting.allocator().alloc(u8, 20);
    counting.allocator().free(again);
    try testing.expectEqual(1, counting.counts().allocations);
}
