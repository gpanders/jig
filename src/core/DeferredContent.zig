//! Sources of the content that `content_read` returns, by ID.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const deep = @import("../base/owned.zig");
const content = @import("../protocol/content.zig");
const Journal = @import("../session/Journal.zig");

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

/// Opaque ID for `content_read`.
pub const Id = [32]u8;

/// The ID of the artifact `name` in a session.
pub fn artifactId(session_id: []const u8, name: []const u8) Id {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    hash.update(session_id);
    hash.update("/");
    hash.update(name);
    const digest = hash.finalResult();
    return std.fmt.bytesToHex(digest[0..16], .lower);
}

/// The parts that a UI receives for a display record. Each artifact is deferred,
/// and the caption or a placeholder stands in for it.
pub fn partsOf(
    arena: Allocator,
    session_id: []const u8,
    parts: []const Journal.Display.Part,
) Allocator.Error!content.Body {
    return partsOfDepth(arena, session_id, parts, 0);
}

fn partsOfDepth(
    arena: Allocator,
    session_id: []const u8,
    parts: []const Journal.Display.Part,
    depth: usize,
) Allocator.Error!content.Body {
    if (parts.len == 0 or depth >= content.max_depth) return &.{};
    const out = try arena.alloc(content.Part, parts.len);
    for (parts, out) |part, *made| {
        const source: ?Journal.Display.Artifact = if (part.artifacts.len > 0) part.artifacts[0] else null;
        const caption = part.caption orelse "";
        const text = if (caption.len > 0)
            caption
        else if (source) |artifact|
            try content.Deferred.placeholder(arena, artifact.mime)
        else
            "";
        var bundle = part.bundle;
        if (text.len > 0 and bundle.plain() == null) {
            const entries = try arena.alloc(content.Bundle.Entry, bundle.entries.len + 1);
            @memcpy(entries[0..bundle.entries.len], bundle.entries);
            entries[bundle.entries.len] = .{ .mime = content.mime_plain, .value = .{ .text = text } };
            bundle = .{ .entries = entries };
        }
        made.* = .{
            .title = part.title,
            .fold = part.fold,
            .id = part.id,
            .layout = part.layout,
            .file = part.file,
            .actions = part.actions,
            .bundle = bundle,
            .deferred = if (source) |artifact| .{
                .id = try arena.dupe(u8, &artifactId(session_id, artifact.file)),
                .mime = artifact.mime,
                .bytes = artifact.bytes,
            } else null,
            .parts = try partsOfDepth(arena, session_id, part.parts, depth + 1),
        };
    }
    return out;
}

/// Makes the artifacts of a display record readable.
pub fn putArtifacts(
    self: *DeferredContent,
    session_id: []const u8,
    agent: []const u8,
    parts: []const Journal.Display.Part,
) Allocator.Error!void {
    return self.putArtifactsDepth(session_id, agent, parts, 0);
}

fn putArtifactsDepth(
    self: *DeferredContent,
    session_id: []const u8,
    agent: []const u8,
    parts: []const Journal.Display.Part,
    depth: usize,
) Allocator.Error!void {
    if (depth >= content.max_depth) return;
    for (parts) |part| {
        if (part.artifacts.len > 0) {
            const artifact = part.artifacts[0];
            try self.put(&artifactId(session_id, artifact.file), .{
                .agent = agent,
                .mime = artifact.mime,
                .body = .{ .artifact = artifact.file },
            });
        }
        try self.putArtifactsDepth(session_id, agent, part.parts, depth + 1);
    }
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
