//! Source registry for `content_read`, keyed by opaque ID.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const deep = @import("../base/owned.zig");
const content = @import("../protocol/content.zig");
const Journal = @import("../session/Journal.zig");
const registry = @import("../tools/registry.zig");
const ConverterPool = @import("ConverterPool.zig");

const DeferredContent = @This();

/// Limit of the content held in memory. The least recently used is removed.
pub const max_memory_bytes: usize = 64 * 1024 * 1024;
/// Maximum number of tracked content IDs, including disk-backed artifacts.
pub const max_entries: usize = 16_384;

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

    fn evictOldest(self: *State, gpa: Allocator, in_memory_only: bool) void {
        var oldest: ?[]const u8 = null;
        var used: u64 = std.math.maxInt(u64);
        var all = self.entries.iterator();
        while (all.next()) |entry| {
            if (in_memory_only and entry.value_ptr.source.body.memory() == 0) continue;
            if (entry.value_ptr.used >= used) continue;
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
    const size = source.body.memory();
    if (size > limit) return;
    {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.entries.getPtr(id)) |entry| {
            entry.used = guard.value.touch();
            return;
        }
    }
    const key = try self.gpa.dupe(u8, id);
    errdefer self.gpa.free(key);
    const copy = try deep.dupe(self.gpa, source);
    errdefer deep.deinit(self.gpa, copy);
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    if (state.entries.getPtr(id)) |entry| {
        entry.used = state.touch();
        self.gpa.free(key);
        deep.deinit(self.gpa, copy);
        return;
    }
    try state.entries.ensureUnusedCapacity(self.gpa, 1);

    while (state.memory > 0 and state.memory + size > limit) state.evictOldest(self.gpa, true);
    while (state.entries.count() >= max_entries) state.evictOldest(self.gpa, false);
    state.entries.putAssumeCapacityNoClobber(key, .{ .source = copy, .used = state.touch() });
    state.memory += size;
    assert(state.memory <= limit);
    assert(state.entries.count() <= max_entries);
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
                .image_size = artifact.image_size,
            } else null,
            .parts = try partsOfDepth(arena, session_id, part.parts, depth + 1),
        };
    }
    return out;
}

/// Registers a display record's artifacts for `content_read`.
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

/// The IDs of the content in `body` that a UI can request, in the order of the
/// parts. Equal content of the same agent has the same ID.
pub fn idsOf(gpa: Allocator, agent: []const u8, body: content.Body) Allocator.Error![]const Id {
    var ids: std.ArrayList(Id) = .empty;
    errdefer ids.deinit(gpa);
    try appendIds(gpa, &ids, agent, body, 0);
    return ids.toOwnedSlice(gpa);
}

fn appendIds(
    gpa: Allocator,
    ids: *std.ArrayList(Id),
    agent: []const u8,
    body: content.Body,
    depth: usize,
) Allocator.Error!void {
    if (depth >= content.max_depth) return;
    for (body) |part| {
        for (part.bundle.entries) |entry| {
            const value = requestable(entry) orelse continue;
            var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
            for ([_][]const u8{ agent, entry.mime, value }) |field| {
                var len: [8]u8 = undefined;
                std.mem.writeInt(u64, &len, field.len, .little);
                hash.update(&len);
                hash.update(field);
            }
            const digest = hash.finalResult();
            try ids.append(gpa, std.fmt.bytesToHex(digest[0..16], .lower));
        }
        try appendIds(gpa, ids, agent, part.parts, depth + 1);
    }
}

/// The encoded value of `entry`, or null when a UI cannot request it.
fn requestable(entry: content.Bundle.Entry) ?[]const u8 {
    if (std.mem.eql(u8, entry.mime, content.mime_plain)) return null;
    const value = switch (entry.value) {
        .text, .json => |value| value,
        .segments => return null,
    };
    return if (value.len > 0) value else null;
}

/// The entry of `body` with this ID. `ids` holds the IDs of `body`.
pub fn entryOf(body: content.Body, ids: []const Id, id: []const u8) ?content.Bundle.Entry {
    for (ids, 0..) |*known, index| {
        if (!std.mem.eql(u8, known, id)) continue;
        var next: usize = 0;
        return entryAt(body, index, &next, 0);
    }
    return null;
}

fn entryAt(body: content.Body, index: usize, next: *usize, depth: usize) ?content.Bundle.Entry {
    if (depth >= content.max_depth) return null;
    for (body) |part| {
        for (part.bundle.entries) |entry| {
            if (requestable(entry) == null) continue;
            if (next.* == index) return entry;
            next.* += 1;
        }
        if (entryAt(part.parts, index, next, depth + 1)) |entry| return entry;
    }
    return null;
}

/// Decodes `entry` into a `Source.Body`, or returns null if invalid.
pub fn bodyOf(arena: Allocator, entry: content.Bundle.Entry) Allocator.Error!?Source.Body {
    const value = requestable(entry) orelse return null;
    if (entry.value == .json) return .{ .json = value };
    if (!Journal.isBinaryArtifactMime(entry.mime)) return .{ .bytes = value };
    const decoder = std.base64.standard.Decoder;
    const bytes = try arena.alloc(u8, decoder.calcSizeForSlice(value) catch return null);
    decoder.decode(bytes, value) catch return null;
    return .{ .bytes = bytes };
}

/// Content of a message that clients can request.
pub const Offer = struct {
    /// The IDs of the parts, as `idsOf` returns them.
    ids: []const Id,
    converters: []const registry.Converter,

    /// Returns `body` with a reference in each part that shows better content
    /// after a conversion to a type in `accept`.
    pub fn refer(
        self: Offer,
        arena: Allocator,
        body: content.Body,
        accept: []const []const u8,
    ) Allocator.Error!content.Body {
        var next: usize = 0;
        const referred = try self.referDepth(arena, body, accept, &next, 0);
        assert(next == self.ids.len);
        return referred;
    }

    fn referDepth(
        self: Offer,
        arena: Allocator,
        body: content.Body,
        accept: []const []const u8,
        next: *usize,
        depth: usize,
    ) Allocator.Error!content.Body {
        if (depth >= content.max_depth) return &.{};
        const out = try arena.dupe(content.Part, body);
        for (out) |*part| {
            const first = next.*;
            for (part.bundle.entries) |entry| {
                if (requestable(entry) != null) next.* += 1;
            }
            part.deferred = self.referenceOf(part.bundle.entries, self.ids[first..next.*], accept);
            part.parts = try self.referDepth(arena, part.parts, accept, next, depth + 1);
        }
        return out;
    }

    fn referenceOf(
        self: Offer,
        entries: []const content.Bundle.Entry,
        ids: []const Id,
        accept: []const []const u8,
    ) ?content.Deferred {
        var shown: content.Acceptance = .none;
        for (entries) |entry| {
            if (std.mem.eql(u8, entry.mime, content.mime_plain)) continue;
            switch (content.acceptance(accept, entry.mime)) {
                .exact => return null,
                .wildcard => shown = .wildcard,
                .none => {},
            }
        }
        return self.convertible(entries, ids, accept, .exact) orelse
            if (shown == .none) self.convertible(entries, ids, accept, .wildcard) else null;
    }

    fn convertible(
        self: Offer,
        entries: []const content.Bundle.Entry,
        ids: []const Id,
        accept: []const []const u8,
        level: content.Acceptance,
    ) ?content.Deferred {
        var index: usize = 0;
        for (entries) |entry| {
            const value = requestable(entry) orelse continue;
            defer index += 1;
            if (!ConverterPool.reaches(self.converters, entry.mime, accept, level)) continue;
            return .{ .id = &ids[index], .mime = entry.mime, .bytes = ConverterPool.sizeOf(entry.mime, value) };
        }
        return null;
    }

    /// Whether a client that accepts `accept` receives the same references
    /// with the converters `other`.
    pub fn sameWith(
        self: Offer,
        arena: Allocator,
        other: []const registry.Converter,
        body: content.Body,
        accept: []const []const u8,
    ) Allocator.Error!bool {
        const changed: Offer = .{ .ids = self.ids, .converters = other };
        return deep.eql(try self.refer(arena, body, accept), try changed.refer(arena, body, accept));
    }
};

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

    const oversized: Source = .{ .agent = "s", .mime = "text/plain", .body = .{ .bytes = "123456789" } };
    try store.putBounded("huge", oversized, 8);
    try testing.expectEqual(null, try store.find(arena, "huge"));
    try testing.expect(try store.find(arena, "a") != null);
    try testing.expect(try store.find(arena, "c") != null);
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

test "a part has a reference when a conversion shows more than its bundle" {
    const Case = struct {
        entries: []const content.Bundle.Entry,
        accept: []const []const u8,
        wanted: ?[]const u8,
    };
    const converters = [_]registry.Converter{
        .{ .name = "svg", .from = .{ .mime = &.{"text/vnd.graphviz"} }, .to = content.mime_svg, .convert = undefined },
        .{
            .name = "png",
            .from = .{ .mime = &.{ content.mime_svg, "image/webp" } },
            .to = "image/png",
            .convert = undefined,
        },
    };
    const graph: content.Bundle.Entry = .{ .mime = "text/vnd.graphviz", .value = .{ .text = "a" } };
    const markdown: content.Bundle.Entry = .{ .mime = content.mime_markdown, .value = .{ .text = "# a" } };
    const table: content.Bundle.Entry = .{ .mime = "text/csv", .value = .{ .text = "a,b" } };
    const photo: content.Bundle.Entry = .{ .mime = "image/webp", .value = .{ .text = "YWJj" } };
    const caption: content.Bundle.Entry = .{ .mime = content.mime_plain, .value = .{ .text = "a" } };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]Case{
        .{ .entries = &.{ caption, graph }, .accept = &.{ "image/png", "text/*" }, .wanted = graph.mime },
        .{ .entries = &.{ graph, markdown }, .accept = &.{ content.mime_markdown, "image/png" }, .wanted = null },
        .{ .entries = &.{ table, graph }, .accept = &.{ "text/*", "image/png" }, .wanted = graph.mime },
        .{ .entries = &.{ table, graph }, .accept = &.{ "text/*", "image/*" }, .wanted = null },
        .{ .entries = &.{graph}, .accept = &.{"image/*"}, .wanted = graph.mime },
        .{ .entries = &.{photo}, .accept = &.{"image/png"}, .wanted = photo.mime },
        .{ .entries = &.{table}, .accept = &.{"image/png"}, .wanted = null },
        .{ .entries = &.{graph}, .accept = &.{}, .wanted = null },
    }) |case| {
        const parts = [_]content.Part{
            .{ .bundle = .{ .entries = &.{table} } },
            .{ .bundle = .{ .entries = case.entries } },
        };
        const ids = try idsOf(arena, "agent", &parts);
        const offer: Offer = .{ .ids = ids, .converters = &converters };
        const referred = try offer.refer(arena, &parts, case.accept);
        const deferred = referred[1].deferred orelse {
            try testing.expectEqual(null, case.wanted);
            continue;
        };
        try testing.expectEqualStrings(case.wanted orelse return error.TestExpectedEqual, deferred.mime);
        const entry = entryOf(&parts, ids, deferred.id) orelse return error.TestExpectedEqual;
        try testing.expectEqualStrings(deferred.mime, entry.mime);
        const body = try bodyOf(arena, entry) orelse return error.TestExpectedEqual;
        try testing.expectEqual(deferred.bytes, body.memory());
    }
}

test "the ID of equal content depends on the agent and the type" {
    const first: content.Bundle.Entry = .{ .mime = "text/csv", .value = .{ .text = "a" } };
    const parts = [_]content.Part{
        .{ .bundle = .{ .entries = &.{first} } },
        .{ .bundle = .{ .entries = &.{.{ .mime = "text/tsv", .value = .{ .text = "a" } }} } },
        .{ .parts = &.{.{ .bundle = .{ .entries = &.{first} } }} },
    };
    const ids = try idsOf(testing.allocator, "one", &parts);
    defer testing.allocator.free(ids);
    const others = try idsOf(testing.allocator, "two", &parts);
    defer testing.allocator.free(others);
    try testing.expectEqual(3, ids.len);
    try testing.expectEqualStrings(&ids[0], &ids[2]);
    try testing.expect(!std.mem.eql(u8, &ids[0], &ids[1]));
    try testing.expect(!std.mem.eql(u8, &ids[0], &others[0]));
}
