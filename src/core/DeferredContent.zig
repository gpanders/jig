//! Sources of the content that `content_read` returns, by ID.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const deep = @import("../base/owned.zig");

const DeferredContent = @This();

/// Limit of the content held in memory. The least recently used is removed.
pub const max_memory_bytes: usize = 64 * 1024 * 1024;

pub const Source = struct {
    /// The agent that produced the content.
    agent: []const u8,
    mime: []const u8,
    body: Body,

    pub const Body = union(enum) {
        /// File name of a session artifact.
        artifact: []const u8,
        /// Raw bytes.
        bytes: []const u8,
        /// JSON text of a structured value.
        json: []const u8,

        fn memory(self: Body) usize {
            return switch (self) {
                .artifact => 0,
                .bytes, .json => |data| data.len,
            };
        }
    };
};

const Entry = struct { source: Source, used: u64 };

const State = struct {
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    memory: usize = 0,
    tick: u64 = 0,

    fn touch(self: *State) u64 {
        self.tick += 1;
        return self.tick;
    }

    fn evictOldest(self: *State, gpa: Allocator) void {
        var oldest: ?[]const u8 = null;
        var used: u64 = std.math.maxInt(u64);
        var all = self.entries.iterator();
        while (all.next()) |entry| {
            if (entry.value_ptr.source.body.memory() == 0 or entry.value_ptr.used >= used) continue;
            oldest = entry.key_ptr.*;
            used = entry.value_ptr.used;
        }
        self.remove(gpa, oldest orelse return);
    }

    fn remove(self: *State, gpa: Allocator, id: []const u8) void {
        const removed = self.entries.fetchRemove(id) orelse return;
        self.memory -= removed.value.source.body.memory();
        gpa.free(removed.key);
        deep.deinit(gpa, removed.value.source);
    }
};

gpa: Allocator,
io: Io,
state: Locked(State) = .init(.{}),

pub fn init(gpa: Allocator, io: Io) DeferredContent {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(self: *DeferredContent) void {
    {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        var all = guard.value.entries.iterator();
        while (all.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            deep.deinit(self.gpa, entry.value_ptr.source);
        }
        guard.value.entries.deinit(self.gpa);
    }
    self.* = undefined;
}

/// Makes a copy of `source` readable as `id`. An ID that exists keeps its source.
pub fn put(self: *DeferredContent, id: []const u8, source: Source) Allocator.Error!void {
    return self.putBounded(id, source, max_memory_bytes);
}

fn putBounded(self: *DeferredContent, id: []const u8, source: Source, limit: usize) Allocator.Error!void {
    const key = try self.gpa.dupe(u8, id);
    errdefer self.gpa.free(key);
    const copy = try deep.dupe(self.gpa, source);
    errdefer deep.deinit(self.gpa, copy);
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    try state.entries.ensureUnusedCapacity(self.gpa, 1);
    if (state.entries.getPtr(id)) |entry| {
        entry.used = state.touch();
        self.gpa.free(key);
        deep.deinit(self.gpa, copy);
        return;
    }

    const size = copy.body.memory();
    while (state.memory > 0 and state.memory + size > limit) state.evictOldest(self.gpa);
    state.entries.putAssumeCapacityNoClobber(key, .{ .source = copy, .used = state.touch() });
    state.memory += size;
}

/// A copy of the source with this ID in `arena`, or null when none exists.
pub fn find(self: *DeferredContent, arena: Allocator, id: []const u8) Allocator.Error!?Source {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const entry = guard.value.entries.getPtr(id) orelse return null;
    entry.used = guard.value.touch();
    return try deep.dupe(arena, entry.source);
}

const testing = std.testing;

test "content in memory is limited and the least recently used is removed first" {
    var store: DeferredContent = .init(testing.allocator, testing.io);
    defer store.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text: Source = .{ .agent = "s", .mime = "text/plain", .body = .{ .bytes = "1234" } };
    try store.putBounded("file", .{ .agent = "s", .mime = "text/plain", .body = .{ .artifact = "a1.txt" } }, 8);
    try store.putBounded("a", text, 8);
    try store.putBounded("b", text, 8);
    try testing.expect(try store.find(arena, "a") != null);
    try store.putBounded("c", text, 8);
    try testing.expectEqual(null, try store.find(arena, "b"));
    const kept = try store.find(arena, "a") orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings("1234", kept.body.bytes);
    try testing.expect(try store.find(arena, "c") != null);
    try testing.expect(try store.find(arena, "file") != null);
}

test "an ID keeps its first source" {
    var store: DeferredContent = .init(testing.allocator, testing.io);
    defer store.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "first", "second" }) |text| {
        try store.put("a", .{ .agent = "s", .mime = "text/plain", .body = .{ .bytes = text } });
    }
    const kept = try store.find(arena_state.allocator(), "a") orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings("first", kept.body.bytes);
}
