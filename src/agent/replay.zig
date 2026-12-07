//! The messages that replay a session to a UI.

const std = @import("std");

const protocol = @import("../protocol/protocol.zig");
const wire = @import("../protocol/wire.zig");
const Journal = @import("../session/Journal.zig");
const provider = @import("../providers/provider.zig");
const content = @import("../protocol/content.zig");

const Allocator = std.mem.Allocator;
const RecordTag = std.meta.Tag(Journal.Record);

/// Replays a page of records directly from an open journal file without reading
/// the entire file into memory. Indexes record offsets with a fixed buffer, then
/// reads and parses only the display records inside the requested window.
pub fn fromFile(
    gpa: Allocator,
    io: std.Io,
    file: std.Io.File,
    before: ?u64,
    limit: ?u32,
    sink: anytype,
) !?u64 {
    if (limit) |n| if (n == 0) return null;
    var index_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer index_arena_state.deinit();
    const index_arena = index_arena_state.allocator();
    const index = try Journal.readFileIndex(gpa, index_arena, io, file);

    const end: usize = if (before) |b| @intCast(@min(b, index.branch.len)) else index.branch.len;
    const start: usize = computeStart(Journal.FileLineRef, index.branch, end, limit);
    std.debug.assert(start <= end);
    std.debug.assert(end <= index.branch.len);

    var line_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer line_arena_state.deinit();
    var hidden: std.ArrayList([]const u8) = .empty;
    const window = index.branch[start..end];
    if (window.len > 0) {
        const first_offset = window[0].offset;
        const last = window[window.len - 1];
        const span_end = last.offset + last.len;
        const can_batch = span_end >= first_offset and (span_end - first_offset) <= (4 << 20);
        if (can_batch) {
            const span_len: usize = @intCast(span_end - first_offset);
            const buf = try gpa.alloc(u8, span_len);
            defer gpa.free(buf);
            const got = try file.readPositionalAll(io, buf, first_offset);
            if (got < span_len) return error.Invalid;
            for (window) |entry| {
                if (!isDisplayRecord(entry.tag)) continue;
                defer _ = line_arena_state.reset(.retain_capacity);
                std.debug.assert(entry.offset >= first_offset);
                std.debug.assert(entry.offset + entry.len <= span_end);
                const rel: usize = @intCast(entry.offset - first_offset);
                const line = buf[rel .. rel + entry.len];
                const record = try Journal.parseRecord(line_arena_state.allocator(), entry.tag, line);
                try emitRecord(gpa, index_arena, &record, &hidden, sink);
            }
        } else {
            var line_buf: std.ArrayList(u8) = .empty;
            defer line_buf.deinit(gpa);
            for (window) |entry| {
                if (!isDisplayRecord(entry.tag)) continue;
                defer _ = line_arena_state.reset(.retain_capacity);
                try line_buf.resize(gpa, entry.len);
                const got = try file.readPositionalAll(io, line_buf.items, entry.offset);
                if (got < entry.len) return error.Invalid;
                const record = try Journal.parseRecord(line_arena_state.allocator(), entry.tag, line_buf.items);
                try emitRecord(gpa, index_arena, &record, &hidden, sink);
            }
        }
    }

    return if (start > 0) @as(u64, @intCast(start)) else null;
}

/// Replays a page of records directly from raw JSONL session text, parsing
/// only the display records inside the requested window. Returns the next
/// `before` cursor, or null when no earlier display records remain.
pub fn fromText(
    gpa: Allocator,
    text: []const u8,
    before: ?u64,
    limit: ?u32,
    sink: anytype,
) !?u64 {
    if (limit) |n| if (n == 0) return null;
    var index_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer index_arena_state.deinit();
    const index_arena = index_arena_state.allocator();
    const index = try Journal.readIndex(index_arena, text);

    const end: usize = if (before) |b| @intCast(@min(b, index.branch.len)) else index.branch.len;
    const start: usize = computeStart(Journal.LineRef, index.branch, end, limit);
    std.debug.assert(start <= end);
    std.debug.assert(end <= index.branch.len);

    var line_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer line_arena_state.deinit();
    var hidden: std.ArrayList([]const u8) = .empty;
    for (index.branch[start..end]) |entry| {
        if (!isDisplayRecord(entry.tag)) continue;
        defer _ = line_arena_state.reset(.retain_capacity);
        const record = try Journal.parseRecord(line_arena_state.allocator(), entry.tag, entry.line);
        try emitRecord(gpa, index_arena, &record, &hidden, sink);
    }

    return if (start > 0) @as(u64, @intCast(start)) else null;
}

/// Turns records in `file.path` before `before` (or through the end when null)
/// into UI messages, taking the last `limit` display records and extending
/// back to the enclosing turn boundary so tool results stay paired with their
/// calls. Returns the next `before` cursor, or null when no earlier display
/// records remain.
pub fn messages(
    gpa: Allocator,
    arena: Allocator,
    file: *const Journal.File,
    before: ?u64,
    limit: ?u32,
    sink: anytype,
) !?u64 {
    if (limit) |n| if (n == 0) return null;
    const end: usize = if (before) |b| @intCast(@min(b, file.path.len)) else file.path.len;
    const start: usize = computeStart(Journal.Record, file.path, end, limit);
    std.debug.assert(start <= end);
    std.debug.assert(end <= file.path.len);

    var hidden: std.ArrayList([]const u8) = .empty;
    for (file.path[start..end]) |*record| {
        try emitRecord(gpa, arena, record, &hidden, sink);
    }

    return if (start > 0) @as(u64, @intCast(start)) else null;
}

fn emitRecord(
    gpa: Allocator,
    arena: Allocator,
    record: *const Journal.Record,
    hidden: *std.ArrayList([]const u8),
    sink: anytype,
) !void {
    switch (record.*) {
        .user => |*user| {
            const text = try gpa.dupe(u8, user.text);
            errdefer gpa.free(text);
            const from = try gpa.dupe(u8, user.from orelse "");
            errdefer gpa.free(from);
            const images = try provider.dupeImages(gpa, user.images);
            sink.send(.{ .user_message = .{ .text = text, .from = from, .images = images, .time = user.time } });
        },
        .assistant => |*assistant| {
            sink.send(.{ .reply_start = .{ .time = assistant.time } });
            if (assistant.thinking.len > 0) sink.send(.{ .thinking_delta = try gpa.dupe(u8, assistant.thinking) });
            if (assistant.text.len > 0) sink.send(.{ .text_delta = try gpa.dupe(u8, assistant.text) });
            for (assistant.calls) |*call| {
                const raw: Journal.Assistant.Shown = .{ .view = .{ .summary = .{ .text = call.args } } };
                const shown = switch (call.shown orelse raw) {
                    .view => |view| view,
                    .nothing => {
                        try hidden.append(arena, try arena.dupe(u8, call.id));
                        continue;
                    },
                };
                sink.send(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), gpa, .{
                    .id = call.id,
                    .name = shown.name orelse call.name,
                    .summary = shown.summary,
                    .body = shown.body,
                }) });
            }
        },
        .tool_result => |*result| {
            for (hidden.items) |id| {
                if (std.mem.eql(u8, id, result.call_id)) return;
            }
            var ui_parts: std.ArrayList(content.Part) = .empty;
            defer ui_parts.deinit(gpa);
            for (result.parts) |part| {
                if (!part.audience.ui()) continue;
                var shown = part;
                shown.audience = .both;
                try ui_parts.append(gpa, shown);
            }
            sink.send(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), gpa, .{
                .call_id = result.call_id,
                .is_error = result.is_error,
                .summary = result.summary,
                .body = ui_parts.items,
                .time = result.time,
            }) });
        },
        .nested_call => |*nested| switch (nested.shown) {
            .nothing => {},
            .view => |view| {
                sink.send(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), gpa, .{
                    .id = nested.call_id,
                    .parent = nested.parent_call_id,
                    .name = view.name orelse nested.name,
                    .summary = view.summary,
                    .body = view.body,
                }) });
                sink.send(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), gpa, .{
                    .call_id = nested.call_id,
                    .is_error = nested.is_error,
                    .summary = nested.summary,
                    .body = nested.body,
                    .time = nested.time,
                    .elapsed_ms = nested.elapsed_ms,
                }) });
            },
        },
        .event => |*event| sink.send(.{ .event = try wire.own(@FieldType(protocol.Message, "event"), gpa, .{
            .source = event.source,
            .text = event.text,
            .body = event.body,
        }) }),
        .compaction => |*done| sink.send(.{ .compaction = .{
            .tokens_before = done.tokens_before,
            .tokens_after = done.tokens_after,
            .elapsed_ms = done.elapsed_ms,
        } }),
        .selection, .usage, .cwd, .title, .restart => {},
    }
}

fn isDisplayRecord(tag: RecordTag) bool {
    return switch (tag) {
        .user, .assistant, .tool_result, .nested_call, .event, .compaction => true,
        .selection, .usage, .cwd, .title, .restart => false,
    };
}

fn isTurnBoundary(tag: RecordTag) bool {
    return switch (tag) {
        .user, .assistant, .event, .compaction => true,
        .tool_result, .nested_call, .selection, .usage, .cwd, .title, .restart => false,
    };
}

fn tagOf(comptime T: type, item: T) RecordTag {
    return if (T == Journal.LineRef or T == Journal.FileLineRef) item.tag else std.meta.activeTag(item);
}

fn computeStart(comptime T: type, path: []const T, end: usize, limit: ?u32) usize {
    std.debug.assert(end <= path.len);
    const max_records = limit orelse return 0;
    std.debug.assert(max_records > 0);
    if (end == 0) return 0;

    var idx = end;
    var count: u32 = 0;
    while (idx > 0 and count < max_records) {
        idx -= 1;
        if (isDisplayRecord(tagOf(T, path[idx]))) count += 1;
    }
    // Extend back to the enclosing turn boundary so tool_result and nested_call
    // records always follow the assistant turn that issued their tool_call.
    while (idx > 0 and !isTurnBoundary(tagOf(T, path[idx]))) {
        idx -= 1;
    }
    // If only metadata records precede `idx`, start at 0 so the caller gets a null cursor.
    for (path[0..idx]) |rec| {
        if (isDisplayRecord(tagOf(T, rec))) return idx;
    }
    return 0;
}

const testing = std.testing;
const CountingAllocator = @import("../base/CountingAllocator.zig");

test "messages paginates on turn boundaries without orphaning tool results" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = [_]Journal.Record{
        .{ .cwd = .{ .id = 1, .parent = null, .time = 0, .cwd = "/tmp" } },
        .{ .user = .{ .id = 2, .parent = 1, .text = "u1", .time = 1 } },
        .{ .assistant = .{ .id = 3, .parent = 2, .model = "m", .text = "a1", .time = 2 } },
        .{ .user = .{ .id = 4, .parent = 3, .text = "u2", .time = 3 } },
        .{ .assistant = .{
            .id = 5,
            .parent = 4,
            .model = "m",
            .text = "",
            .time = 4,
            .calls = &.{.{ .id = "c1", .name = "read", .args = "{}" }},
        } },
        .{ .tool_result = .{ .id = 6, .parent = 5, .call_id = "c1", .is_error = false, .time = 5, .parts = &.{} } },
        .{ .assistant = .{ .id = 7, .parent = 6, .model = "m", .text = "a2", .time = 6 } },
    };
    const file: Journal.File = .{
        .id = "s",
        .path = &path,
        .used = .{},
        .last_request = null,
        .leaf = 7,
        .valid_len = 0,
    };

    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    var zero: Collector = .{ .gpa = testing.allocator };
    defer zero.deinit();
    try testing.expectEqual(@as(?u64, null), try messages(testing.allocator, arena, &file, null, 0, &zero));
    try testing.expectEqual(@as(usize, 0), zero.items.items.len);

    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const cursor1 = try messages(testing.allocator, arena, &file, null, 2, &page1);
    try testing.expectEqual(@as(?u64, 4), cursor1);
    try testing.expectEqual(@as(usize, 5), page1.items.items.len);
    try testing.expectEqual(.reply_start, std.meta.activeTag(page1.items.items[0]));
    try testing.expectEqual(.tool_call, std.meta.activeTag(page1.items.items[1]));
    try testing.expectEqual(.tool_result, std.meta.activeTag(page1.items.items[2]));
    try testing.expectEqual(.reply_start, std.meta.activeTag(page1.items.items[3]));
    try testing.expectEqual(.text_delta, std.meta.activeTag(page1.items.items[4]));

    var page2: Collector = .{ .gpa = testing.allocator };
    defer page2.deinit();
    const cursor2 = try messages(testing.allocator, arena, &file, cursor1, 3, &page2);
    try testing.expectEqual(@as(?u64, null), cursor2);
    try testing.expectEqual(@as(usize, 4), page2.items.items.len);
    try testing.expectEqualStrings("u1", page2.items.items[0].user_message.text);
    try testing.expectEqualStrings("a1", page2.items.items[2].text_delta);
    try testing.expectEqualStrings("u2", page2.items.items[3].user_message.text);
}

test "fromText paginates large sessions without parsing records outside the page" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(
        testing.allocator,
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/work\",\"time\":1}\n",
    );

    const payload = try testing.allocator.alloc(u8, 4096);
    defer testing.allocator.free(payload);
    @memset(payload, 'a');

    var id: u32 = 0;
    for (0..80) |turn| {
        if (id == 0) {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":null,\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, turn },
            );
        } else {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":{d},\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, id - 1, turn },
            );
        }
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"assistant\",\"id\":{d},\"parent\":{d},\"time\":2,\"model\":\"m\",\"text\":\"a{d}\"," ++
                "\"calls\":[{{\"id\":\"c{d}\",\"name\":\"read\",\"args\":\"{{}}\"}}]}}\n",
            .{ id, id - 1, turn, turn },
        );
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"tool_result\",\"id\":{d},\"parent\":{d},\"time\":3,\"call_id\":\"c{d}\"," ++
                "\"is_error\":false,\"summary\":{{\"text\":\"ok\"}}," ++
                "\"parts\":[{{\"bundle\":{{\"text/plain\":\"{s}\\n\"}}}}]}}\n",
            .{ id, id - 1, turn, payload },
        );
        id += 1;
    }

    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    var counting = CountingAllocator.init(testing.allocator);
    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const cursor1 = try fromText(counting.allocator(), text.items, null, 2, &page1);
    try testing.expectEqual(@as(?u64, 238), cursor1);
    try testing.expectEqual(@as(usize, 4), page1.items.items.len);
    try testing.expectEqual(.reply_start, std.meta.activeTag(page1.items.items[0]));
    try testing.expectEqual(.text_delta, std.meta.activeTag(page1.items.items[1]));
    try testing.expectEqual(.tool_call, std.meta.activeTag(page1.items.items[2]));
    try testing.expectEqual(.tool_result, std.meta.activeTag(page1.items.items[3]));
    // Must not parse or unescape the 79 earlier 8 KiB tool_result lines (~640 KiB).
    try testing.expect(counting.counts().bytes < text.items.len / 4);
}

test "fromText follows active branch with reordered keys and hides omitted calls" {
    const text =
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/work\",\"time\":1}\n" ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"root\"}\n" ++
        "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":\"left\"}\n" ++
        "{\"id\":2,\"parent\":0,\"type\":\"user\",\"time\":3,\"text\":\"branch\"}\n" ++
        "{\"type\":\"assistant\",\"id\":3,\"parent\":2,\"time\":4,\"model\":\"m\",\"text\":\"right\"," ++
        "\"calls\":[{\"id\":\"h1\",\"name\":\"secret\",\"args\":\"{}\",\"shown\":false}," ++
        "{\"id\":\"v1\",\"name\":\"read\",\"args\":\"{}\"}]}\n" ++
        "{\"type\":\"tool_result\",\"id\":4,\"parent\":3,\"time\":5,\"call_id\":\"h1\"," ++
        "\"is_error\":false,\"parts\":[{\"bundle\":{\"text/plain\":\"hidden\"}}]}\n" ++
        "{\"type\":\"tool_result\",\"id\":5,\"parent\":4,\"time\":6,\"call_id\":\"v1\"," ++
        "\"is_error\":false,\"summary\":{\"text\":\"v1-ok\"},\"parts\":[{\"bundle\":{\"text/plain\":\"shown\"}}]}\n";
    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    var out: Collector = .{ .gpa = testing.allocator };
    defer out.deinit();
    const cursor = try fromText(testing.allocator, text, null, 10, &out);
    try testing.expectEqual(@as(?u64, null), cursor);
    try testing.expectEqual(@as(usize, 6), out.items.items.len);
    try testing.expectEqualStrings("root", out.items.items[0].user_message.text);
    try testing.expectEqualStrings("branch", out.items.items[1].user_message.text);
    try testing.expectEqual(.reply_start, std.meta.activeTag(out.items.items[2]));
    try testing.expectEqualStrings("right", out.items.items[3].text_delta);
    try testing.expectEqualStrings("v1", out.items.items[4].tool_call.id);
    try testing.expectEqualStrings("v1", out.items.items[5].tool_result.call_id);
}

test "fromFile paginates a large journal file without reading the whole file into memory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = try testing.allocator.alloc(u8, 4096);
    defer testing.allocator.free(payload);
    @memset(payload, 'b');

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(
        testing.allocator,
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/work\",\"time\":1}\n",
    );
    var id: u32 = 0;
    for (0..80) |turn| {
        if (id == 0) {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":null,\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, turn },
            );
        } else {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":{d},\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, id - 1, turn },
            );
        }
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"assistant\",\"id\":{d},\"parent\":{d},\"time\":2,\"model\":\"m\",\"text\":\"a{d}\"," ++
                "\"calls\":[{{\"id\":\"c{d}\",\"name\":\"read\",\"args\":\"{{}}\"}}]}}\n",
            .{ id, id - 1, turn, turn },
        );
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"tool_result\",\"id\":{d},\"parent\":{d},\"time\":3,\"call_id\":\"c{d}\"," ++
                "\"is_error\":false,\"summary\":{{\"text\":\"ok\"}}," ++
                "\"parts\":[{{\"bundle\":{{\"text/plain\":\"{s}\\n\"}}}}]}}\n",
            .{ id, id - 1, turn, payload },
        );
        id += 1;
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "session.jsonl", .data = text.items });

    const file = try tmp.dir.openFile(testing.io, "session.jsonl", .{ .mode = .read_only });
    defer file.close(testing.io);

    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    var counting = CountingAllocator.init(testing.allocator);
    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const cursor1 = try fromFile(counting.allocator(), testing.io, file, null, 2, &page1);
    try testing.expectEqual(@as(?u64, 238), cursor1);
    try testing.expectEqual(@as(usize, 4), page1.items.items.len);
    try testing.expectEqualStrings("a79", page1.items.items[1].text_delta);
    try testing.expect(counting.counts().peak < text.items.len / 4);
    try testing.expect(counting.counts().bytes < text.items.len / 4);

    var page2: Collector = .{ .gpa = testing.allocator };
    defer page2.deinit();
    const cursor2 = try fromFile(testing.allocator, testing.io, file, cursor1, 3, &page2);
    try testing.expectEqual(@as(?u64, 235), cursor2);
    try testing.expectEqualStrings("a78", page2.items.items[1].text_delta);
}
